import AppKit
import Network
import WebKit
import UserNotifications
import ServiceManagement

let names = ["微信", "QQ"]

let appTitle = "NAS 聊天"

// MARK: - Home-network entry
//
// A server that offers a home-network entry publishes it at /mobile/lan-config.json and its private root
// certificate at /mobile/lan-root.cer. The app learns both from the public address you entered (over normal,
// publicly trusted HTTPS) and then trusts that certificate only for that one private address and port.

struct HomeEntry {
    let origin: URL          // https://192.168.1.2:8443
    let anchor: SecCertificate

    var host: String { origin.host ?? "" }
    var port: Int { origin.port ?? 443 }

    static func isPrivate(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 10 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1]))
    }

    /// Accepts only an HTTPS address on a private IPv4 host, without credentials.
    static func origin(from text: String) -> URL? {
        guard var parts = URLComponents(string: text), parts.scheme?.lowercased() == "https", let host = parts.host,
              isPrivate(host), parts.user == nil, parts.password == nil else { return nil }
        parts.path = ""; parts.query = nil; parts.fragment = nil
        return parts.url
    }

    static func certificate(_ data: Data) -> SecCertificate? {
        if let text = String(data: data, encoding: .ascii), text.contains("-----BEGIN CERTIFICATE-----") {
            let body = text.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
            return Data(base64Encoded: body, options: .ignoreUnknownCharacters).flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        }
        return SecCertificateCreateWithData(nil, data as CFData)
    }

    func credential(for challenge: URLAuthenticationChallenge) -> URLCredential? {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, space.host == host, space.port == port,
              let trust = space.serverTrust else { return nil }
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
        SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        return SecTrustEvaluateWithError(trust, nil) ? URLCredential(trust: trust) : nil
    }
}

/// Short requests outside the pages: reaching the home entry, and fetching its certificate.
final class HomeNetwork: NSObject, URLSessionDelegate {
    static let shared = HomeNetwork()
    var entries: () -> [HomeEntry] = { [] }
    lazy var quick: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// Only a quick, trusted answer from the home entry counts as being at home.
    func reachable(_ entry: HomeEntry, _ done: @escaping (Bool) -> Void) {
        var request = URLRequest(url: entry.origin.appendingPathComponent("mobile/manifest.json"))
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        quick.dataTask(with: request) { _, response, error in
            let ok = error == nil && (response as? HTTPURLResponse)?.statusCode == 200
            DispatchQueue.main.async { done(ok) }
        }.resume()
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if let entry = entries().first(where: { $0.host == space.host && $0.port == space.port }) {
            if let credential = entry.credential(for: challenge) { completionHandler(.useCredential, credential) }
            else { completionHandler(.cancelAuthenticationChallenge, nil) }
        } else { completionHandler(.performDefaultHandling, nil) }
    }
}

final class EventFeed: NSObject, URLSessionDelegate {
    enum State { case starting, listening, signedOut, offline, unsupported }
    let index: Int
    var chooseRoute: ((Int, @escaping (Bool) -> Void) -> Void)?
    var publicURL: ((Int) -> URL?)?
    var homeEntry: ((Int) -> HomeEntry?)?
    var state = State.starting { didSet { if state != oldValue { onState?() } } }
    var onState: (() -> Void)?
    var onEvents: ((Int, [[String: Any]]) -> Void)?
    var after: Int?
    var boot = ""
    var lan: Bool?
    var generation = 0
    var failures = 0
    var task: URLSessionDataTask?
    var timer: Timer?
    lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 40
        config.timeoutIntervalForResource = 45
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()
    init(_ index: Int) { self.index = index }

    /// Starts over at once, e.g. after signing in, a network change or waking from sleep.
    func restart(reroute: Bool) {
        if reroute { lan = nil }
        generation += 1
        timer?.invalidate()
        timer = nil
        task?.cancel()
        task = nil
        failures = 0
        poll()
    }
    func later(_ seconds: TimeInterval) {
        let current = generation
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self = self, self.generation == current else { return }
            self.poll()
        }
    }
    func poll() {
        let current = generation
        guard let lan = lan else {
            guard let chooseRoute = chooseRoute else { state = .offline; later(60); return }
            chooseRoute(index) { [weak self] home in
                guard let self = self, self.generation == current else { return }
                self.lan = home
                self.poll()
            }
            return
        }
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self = self, self.generation == current else { return }
            let now = Date()
            // The same session is valid on the home and the public entry, so either cookie will do.
            guard let publicURL = self.publicURL?(self.index), let publicHost = publicURL.host else { self.state = .offline; self.later(60); return }
            let home = self.homeEntry?(self.index)
            let domains = [publicHost, home?.host ?? ""]
            let cookie = cookies.filter {
                $0.name == ["__Host-nas_wechat", "__Host-nas_qq"][self.index] && $0.isSecure
                    && domains.contains($0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
                    && ($0.expiresDate ?? .distantFuture) > now
            }.max { ($0.expiresDate ?? .distantFuture) < ($1.expiresDate ?? .distantFuture) }
            guard let cookie = cookie else {
                self.state = .signedOut
                self.later(60)
                return
            }
            var parts = URLComponents()
            let destination = lan ? (home?.origin ?? publicURL) : publicURL
            parts.scheme = "https"
            parts.host = destination.host
            parts.port = destination.port
            parts.path = "/mobile-api/events"
            var query = [URLQueryItem(name: "wait", value: "20"),
                         URLQueryItem(name: "preview", value: UserDefaults.standard.bool(forKey: "notifyPreview") ? "1" : "0")]
            if let after = self.after {
                query += [URLQueryItem(name: "after", value: String(after)), URLQueryItem(name: "boot", value: self.boot)]
            }
            parts.queryItems = query
            var request = URLRequest(url: parts.url!)
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue(cookie.name + "=" + cookie.value, forHTTPHeaderField: "Cookie")
            let task = self.session.dataTask(with: request) { [weak self] data, response, error in
                guard let self = self, self.generation == current else { return }
                self.finished(data, response as? HTTPURLResponse, error)
            }
            self.task = task
            task.resume()
        }
    }
    func finished(_ data: Data?, _ response: HTTPURLResponse?, _ error: Error?) {
        task = nil
        let status = response?.statusCode ?? 0
        if status == 401 {
            state = .signedOut
            after = nil
            later(60)
            return
        }
        guard error == nil, status == 200, let data = data,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let latest = json["latest"] as? Int, let boot = json["boot"] as? String else {
            failures += 1
            // A gateway without the feed answers 404: check again now and then, without hammering it.
            state = status == 404 ? .unsupported : .offline
            if lan == true { lan = nil }  // the Mac may have left home: probe the route again
            later(status == 404 ? 600 : min(60, pow(2, Double(min(failures, 6)))))
            return
        }
        failures = 0
        state = .listening
        let events = json["events"] as? [[String: Any]] ?? []
        if after != nil && !events.isEmpty { onEvents?(index, events) }
        after = latest
        self.boot = boot
        poll()
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let entry = homeEntry?(index), challenge.protectionSpace.host == entry.host, challenge.protectionSpace.port == entry.port {
            if let credential = entry.credential(for: challenge) { completionHandler(.useCredential, credential) }
            else { completionHandler(.cancelAuthenticationChallenge, nil) }
        } else { completionHandler(.performDefaultHandling, nil) }
    }
}

final class ChatApp: NSObject, NSApplicationDelegate, WKUIDelegate, WKNavigationDelegate, UNUserNotificationCenterDelegate, WKHTTPCookieStoreObserver, NSMenuDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 730),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    let pages = NSView()
    let emptyPage = NSView()
    var prewarm: DispatchWorkItem?
    lazy var picker = NSSegmentedControl(labels: names, trackingMode: .selectOne, target: self, action: #selector(selectTab))
    var browsers: [WKWebView?] = [nil, nil]
    var failures: [String?] = [nil, nil]
    var onLan = [false, false]
    var routeChecks: [UUID?] = [nil, nil]
    var ready = [false, false]
    var starting = [false, false]
    var pendingPathCheck: DispatchWorkItem?
    var lastCheck = Date.distantPast
    let pathMonitor = NWPathMonitor()
    var active = 0
    let errorLabel = NSTextField(wrappingLabelWithString: "")
    lazy var retry = NSButton(title: "重新连接", target: self, action: #selector(reloadPage))
    let progress = NSProgressIndicator()
    lazy var errorBox = NSStackView(views: [progress, errorLabel, retry])
    lazy var lanItem = NSMenuItem(title: "优先家里直连", action: #selector(toggleLan), keyEquivalent: "")
    let defaults = UserDefaults.standard

    let feeds = names.indices.map { EventFeed($0) }
    var unread = [0, 0]
    var notificationsAllowed: Bool?
    let notifyMenu = NSMenu(title: "通知")

    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: ["preferLan": true, "notifyPreview": false])
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
            DispatchQueue.main.async { self?.notificationsAllowed = granted }
        }
        WKWebsiteDataStore.default().httpCookieStore.add(self)
        for feed in feeds {
            feed.chooseRoute = { [weak self] i, done in self?.route(i, done) }
            feed.publicURL = { [weak self] i in self?.origin(i) }
            feed.homeEntry = { [weak self] i in self?.home(i) }
            feed.onEvents = { [weak self] i, events in self?.deliver(i, events) }
            feed.restart(reroute: true)
        }
        HomeNetwork.shared.entries = { [weak self] in self.map { s in names.indices.compactMap { s.home($0) } } ?? [] }
        buildMenu()
        let root = NSView()
        let bar = NSView()
        let divider = NSBox()
        divider.boxType = .separator
        window.contentView = root
        window.title = appTitle
        window.minSize = NSSize(width: 620, height: 440)
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("MainWindow")
        window.setFrameUsingName("MainWindow")
        for child in [bar, divider, pages] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        bar.addSubview(picker)
        picker.translatesAutoresizingMaskIntoConstraints = false
        picker.segmentStyle = .rounded
        for i in names.indices { picker.setWidth(80, forSegment: i) }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor), bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor), bar.heightAnchor.constraint(equalToConstant: 43),
            picker.centerXAnchor.constraint(equalTo: bar.centerXAnchor), picker.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            divider.topAnchor.constraint(equalTo: bar.bottomAnchor), divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pages.topAnchor.constraint(equalTo: divider.bottomAnchor), pages.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pages.trailingAnchor.constraint(equalTo: root.trailingAnchor), pages.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        emptyPage.wantsLayer = true
        emptyPage.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        emptyPage.frame = pages.bounds
        emptyPage.autoresizingMask = [.width, .height]
        pages.addSubview(emptyPage)
        errorBox.orientation = .vertical
        errorBox.spacing = 12
        errorLabel.alignment = .center
        errorLabel.textColor = .secondaryLabelColor
        progress.style = .spinning
        progress.controlSize = .small
        errorBox.translatesAutoresizingMaskIntoConstraints = false
        pages.addSubview(errorBox)
        NSLayoutConstraint.activate([
            errorBox.centerXAnchor.constraint(equalTo: pages.centerXAnchor),
            errorBox.centerYAnchor.constraint(equalTo: pages.centerYAnchor),
            errorBox.widthAnchor.constraint(lessThanOrEqualTo: pages.widthAnchor, multiplier: 0.85)
        ])
        show(defaults.integer(forKey: "lastChat") == 1 ? 1 : 0)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Arriving home, leaving, waking from sleep or coming back to the app re-checks the route.
        var firstPath = true
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            if firstPath { firstPath = false; return }
            self?.scheduleRouteCheck()
        }
        pathMonitor.start(queue: .main)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRouteCheck()
        }
    }

    func scheduleRouteCheck() {
        pendingPathCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            self?.recheckRoutes(force: true)
            self?.feeds.forEach { $0.restart(reroute: true) }
        }
        pendingPathCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: check)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        recheckRoutes(force: false)
        if window.isVisible && !window.isMiniaturized { markRead(active) }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async { self?.notificationsAllowed = [.authorized, .provisional].contains(settings.authorizationStatus) }
        }
    }
    // MARK: Notifications

    /// The person is already looking at this chat: no banner, no badge.
    func watching(_ i: Int) -> Bool {
        NSApp.isActive && window.isVisible && !window.isMiniaturized && active == i && failures[i] == nil
    }
    func deliver(_ i: Int, _ events: [[String: Any]]) {
        guard !watching(i) else { return }
        let center = UNUserNotificationCenter.current()
        for event in events.suffix(5) {
            let title = (event["title"] as? String) ?? "", body = (event["body"] as? String) ?? ""
            let content = UNMutableNotificationContent()
            if !defaults.bool(forKey: "notifyPreview") || title.isEmpty {
                content.title = names[i]
                content.body = "有新消息"
            } else {
                content.title = title
                content.subtitle = names[i]
                content.body = body.isEmpty ? "有新消息" : body
            }
            content.sound = .default
            content.threadIdentifier = "chat-\(i)"
            content.userInfo = ["chat": i]
            let id = "chat-\(i)-\(feeds[i].boot)-\((event["id"] as? Int) ?? 0)"
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
        unread[i] += events.count
        updateBadges()
    }
    func markRead(_ i: Int) {
        guard unread[i] > 0 else { return }
        unread[i] = 0
        updateBadges()
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            let ids = delivered.filter { $0.request.content.threadIdentifier == "chat-\(i)" }.map { $0.request.identifier }
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }
    func updateBadges() {
        let total = unread.reduce(0, +)
        NSApp.dockTile.badgeLabel = total > 0 ? String(total) : nil
        for i in names.indices { picker.setLabel(names[i] + (unread[i] > 0 ? " ●" : ""), forSegment: i) }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let i = response.notification.request.content.userInfo["chat"] as? Int, names.indices.contains(i) {
            DispatchQueue.main.async {
                self.window.makeKeyAndOrderFront(nil)
                self.show(i)
                NSApp.activate(ignoringOtherApps: true)
                self.markRead(i)
            }
        }
        completionHandler()
    }
    /// Signing in on a page sets its cookie: start that chat's feed straight away.
    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        DispatchQueue.main.async {
            for feed in self.feeds where feed.state == .signedOut { feed.restart(reroute: false) }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if notificationsAllowed == false {
            menu.addItem(withTitle: "系统通知已关闭，请在通知设置里允许", action: nil, keyEquivalent: "")
        }
        for (i, feed) in feeds.enumerated() {
            let state: String
            switch feed.state {
            case .starting: state = "连接中…"
            case .listening: state = "正在接收新消息" + (feed.lan == true ? "（家里直连）" : "")
            case .signedOut: state = "未登录，请先在" + names[i] + "页面登录"
            case .offline: state = "连接中断，正在重试"
            case .unsupported: state = "NAS 端还没有新消息接口"
            }
            menu.addItem(withTitle: names[i] + "：" + state, action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())
        let preview = menu.addItem(withTitle: "通知显示消息内容", action: #selector(togglePreview), keyEquivalent: "")
        preview.target = self
        preview.state = defaults.bool(forKey: "notifyPreview") ? .on : .off
        let login = menu.addItem(withTitle: "登录 Mac 时自动打开（关闭窗口后照常提醒）", action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(withTitle: "通知设置…", action: #selector(openNotificationSettings), keyEquivalent: "").target = self
    }
    @objc func togglePreview() {
        defaults.set(!defaults.bool(forKey: "notifyPreview"), forKey: "notifyPreview")
        feeds.forEach { $0.restart(reroute: false) }
    }
    @objc func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法设置登录时打开"
            alert.informativeText = "可以在 系统设置 → 通用 → 登录项 里手动添加「" + appTitle + "」。"
            alert.runModal()
        }
    }
    @objc func openNotificationSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=" + (Bundle.main.bundleIdentifier ?? ""))!
        NSWorkspace.shared.open(url)
    }



    func buildMenu() {
        let main = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            main.addItem(item)
            let menu = NSMenu(title: title)
            item.submenu = menu
            return menu
        }
        let app = submenu(appTitle)
        app.addItem(withTitle: "设置当前服务地址…", action: #selector(configure), keyEquivalent: ",").target = self
        lanItem.target = self
        lanItem.state = defaults.bool(forKey: "preferLan") ? .on : .off
        app.addItem(lanItem)
        let notificationItem = NSMenuItem(title: "通知", action: nil, keyEquivalent: "")
        notificationItem.submenu = notifyMenu
        notifyMenu.delegate = self
        app.addItem(notificationItem)
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏" + appTitle, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "退出" + appTitle, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu("编辑")
        for (title, command, key) in [("撤销","undo:","z"),("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle: title, action: Selector(command), keyEquivalent: key)
        }
        let view = submenu("显示")
        for i in names.indices {
            let item = view.addItem(withTitle: names[i], action: #selector(menuTab(_:)), keyEquivalent: String(i+1))
            item.target = self
            item.tag = i
        }
        view.addItem(.separator())
        view.addItem(withTitle: "重新载入", action: #selector(reloadPage), keyEquivalent: "r").target = self
        view.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = main
    }

    // MARK: Addresses

    func origin(_ i: Int) -> URL? {
        guard let value = defaults.string(forKey: "origin" + String(i)) else { return nil }
        return URL(string: value)
    }
    /// The home entry learned from this chat's public address, if any.
    func home(_ i: Int) -> HomeEntry? {
        guard let public_ = origin(i), defaults.string(forKey: "lanFor" + String(i)) == public_.absoluteString,
              let text = defaults.string(forKey: "lanOrigin" + String(i)), let lan = HomeEntry.origin(from: text),
              let data = defaults.data(forKey: "lanCA" + String(i)), let anchor = HomeEntry.certificate(data) else { return nil }
        return HomeEntry(origin: lan, anchor: anchor)
    }
    func entry(_ i: Int) -> URL? {
        let base = onLan[i] ? home(i)?.origin : origin(i)
        return base?.appendingPathComponent("mobile/desktop.html")
    }
    func allowed(_ url: URL, _ i: Int) -> Bool {
        guard url.scheme == "https", let host = url.host else { return false }
        let port = url.port ?? 443
        if let o = origin(i), host == o.host, port == (o.port ?? 443) { return true }
        if let h = home(i), host == h.host, port == h.port { return true }
        return false
    }
    func updateTitle() {
        window.title = names[active] + (onLan[active] ? " · 家里直连" : "") + " · " + appTitle
    }

    // MARK: Route choice

    /// Picks the home entry when it answers quickly, otherwise the public address.
    func route(_ i: Int, _ done: @escaping (Bool) -> Void) {
        guard defaults.bool(forKey: "preferLan"), let h = home(i) else { done(false); return }
        HomeNetwork.shared.reachable(h, done)
    }
    func connect(_ i: Int, reload: Bool = false, replaceCheck: Bool = false) {
        guard let web = browsers[i], replaceCheck || routeChecks[i] == nil else { return }
        let check = UUID()
        routeChecks[i] = check
        if reload || !ready[i] {
            starting[i] = true
            if i == active { displayError() }
        }
        route(i) { [weak self, weak web] lan in
            guard let self = self, let web = web, self.browsers[i] === web,
                  self.routeChecks[i] == check else { return }
            self.routeChecks[i] = nil
            if lan != self.onLan[i] || self.failures[i] != nil || (web.url == nil && !web.isLoading) {
                self.onLan[i] = lan
                if let url = self.entry(i) { web.load(URLRequest(url: url)) }
            } else if reload {
                web.reload()
            }
            if i == self.active { self.updateTitle() }
        }
    }
    func recheckRoutes(force: Bool) {
        guard force || Date().timeIntervalSince(lastCheck) > 30 else { return }
        lastCheck = Date()
        for i in names.indices where browsers[i] != nil && browsers[i]?.isLoading == false {
            connect(i)
        }
    }
    @objc func toggleLan() {
        let enabled = !defaults.bool(forKey: "preferLan")
        defaults.set(enabled, forKey: "preferLan")
        lanItem.state = enabled ? .on : .off
        for i in names.indices { connect(i, replaceCheck: true) }
    }

    /// After the public page loads (signed in), learn the home entry from it.
    func discover(_ i: Int, _ web: WKWebView) {
        guard let public_ = origin(i), defaults.bool(forKey: "preferLan") else { return }
        let script = "const r = await fetch('/mobile/lan-config.json', {cache: 'no-store'}); return r.ok ? (await r.json()).url : null;"
        web.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { [weak self] result in
            guard let self = self, case .success(let value) = result, let text = value as? String,
                  let lan = HomeEntry.origin(from: text), self.origin(i) == public_ else { return }
            var request = URLRequest(url: public_.appendingPathComponent("mobile/lan-root.cer"))
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            URLSession.shared.dataTask(with: request) { data, response, _ in
                guard let data = data, (response as? HTTPURLResponse)?.statusCode == 200, HomeEntry.certificate(data) != nil else { return }
                DispatchQueue.main.async {
                    guard self.origin(i) == public_ else { return }
                    let known = self.home(i)
                    self.defaults.set(public_.absoluteString, forKey: "lanFor" + String(i))
                    self.defaults.set(lan.absoluteString, forKey: "lanOrigin" + String(i))
                    self.defaults.set(data, forKey: "lanCA" + String(i))
                    if known?.origin != lan { self.lastCheck = .distantPast; self.recheckRoutes(force: true) }
                }
            }.resume()
        }
    }

    // MARK: Pages

    @objc func selectTab() { show(picker.selectedSegment) }
    @objc func menuTab(_ sender: NSMenuItem) { show(sender.tag) }
    func browser(_ index: Int) -> WKWebView {
        if let web = browsers[index] { return web }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let web = WKWebView(frame: pages.bounds, configuration: config)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.autoresizingMask = [.width, .height]
        browsers[index] = web
        pages.addSubview(web, positioned: .below, relativeTo: emptyPage)
        connect(index)
        return web
    }

    func show(_ index: Int) {
        guard names.indices.contains(index) else { return }
        active = index
        markRead(index)
        picker.selectedSegment = index
        updateTitle()
        defaults.set(index, forKey: "lastChat")
        let front = origin(index) == nil ? emptyPage : browser(index)
        let order = [front, errorBox]
        order.withUnsafeBufferPointer { buffer in
            pages.sortSubviews({ left, right, context in
                let views = context!.assumingMemoryBound(to: NSView.self)
                func rank(_ view: NSView) -> Int {
                    if view === views[1] { return 2 }
                    return view === views[0] ? 1 : 0
                }
                let lhs = rank(left), rhs = rank(right)
                return lhs == rhs ? .orderedSame : lhs < rhs ? .orderedAscending : .orderedDescending
            }, context: UnsafeMutableRawPointer(mutating: buffer.baseAddress!))
        }
        window.makeFirstResponder(front)
        displayError()
    }

    func warmOtherTab(after index: Int) {
        let other = 1 - index
        guard active == index, browsers[other] == nil, let current = origin(index),
              let next = origin(other), current.host != next.host || current.port != next.port else { return }
        prewarm?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.active == index, NSApp.isActive, self.browsers[other] == nil,
                  self.origin(index) == current, self.origin(other) == next else { return }
            _ = self.browser(other)
        }
        prewarm = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: work)
    }
    @objc func configure() {
        let alert = NSAlert()
        alert.messageText = names[active] + " 服务地址"
        alert.informativeText = "输入 NAS 服务的 HTTPS 域名，可包含端口。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 330, height: 24))
        field.placeholderString = "https://chat.example.com"
        field.stringValue = defaults.string(forKey: "origin" + String(active)) ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        while alert.runModal() == .alertFirstButtonReturn {
            let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard var parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
                  let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
                  parts.query == nil, parts.fragment == nil,
                  ["", "/", "/mobile/", "/mobile/desktop.html"].contains(parts.path) else {
                alert.informativeText = "请输入有效的 HTTPS 服务地址，例如 https://chat.example.com"
                continue
            }
            parts.path = ""
            guard let origin = parts.url?.absoluteString else { continue }
            if defaults.string(forKey: "origin" + String(active)) == origin { return }
            defaults.set(origin, forKey: "origin" + String(active))
            for key in ["lanFor", "lanOrigin", "lanCA"] { defaults.removeObject(forKey: key + String(active)) }
            browsers[active]?.removeFromSuperview()
            browsers[active] = nil
            failures[active] = nil
            ready[active] = false
            routeChecks[active] = nil
            onLan[active] = false
            show(active)
            return
        }
    }
    func displayError() {
        let loading = starting[active]
        let unconfigured = origin(active) == nil
        let failure = failures[active]
        errorBox.isHidden = !loading && !unconfigured && failure == nil
        progress.isHidden = !loading
        if loading { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        retry.isHidden = loading
        retry.title = unconfigured ? "设置地址…" : "重新连接"
        if unconfigured {
            errorLabel.stringValue = "设置" + names[active] + "服务的 HTTPS 地址以开始使用"
        } else if loading {
            errorLabel.stringValue = "正在连接" + names[active] + "…"
        } else {
            errorLabel.stringValue = failure ?? ""
        }
    }
    @objc func reloadPage() {
        guard browsers[active] != nil else { configure(); return }
        connect(active, reload: true, replaceCheck: true)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let i = browsers.firstIndex(where: { $0 === webView }) else { return }
        ready[i] = true
        starting[i] = false
        failures[i] = nil
        if i == active { displayError() }
        if webView.url?.path == "/mobile/desktop.html" {
            if !onLan[i] { discover(i, webView) }
            warmOtherTab(after: i)
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(webView, error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(webView, error) }
    func failed(_ web: WKWebView, _ error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled, let i = browsers.firstIndex(where: { $0 === web }) else { return }
        if onLan[i] {
            // The home entry stopped answering (for example the Mac just left home): use the public address.
            onLan[i] = false
            if let url = entry(i) { web.load(URLRequest(url: url)) }
            if i == active { updateTitle() }
            return
        }
        starting[i] = false
        failures[i] = error.localizedDescription
        if i == active { displayError() }
    }
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if let i = browsers.firstIndex(where: { $0 === webView }), let h = home(i), space.host == h.host, space.port == h.port {
            if let credential = h.credential(for: challenge) { completionHandler(.useCredential, credential) }
            else { completionHandler(.cancelAuthenticationChallenge, nil) }
        } else { completionHandler(.performDefaultHandling, nil) }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame != false, let url = action.request.url else { decisionHandler(.allow); return }
        if let i = browsers.firstIndex(where: { $0 === webView }), allowed(url, i) {
            if action.targetFrame == nil { decisionHandler(.cancel); webView.load(action.request) }
            else { decisionHandler(.allow) }
        } else {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated && url.scheme == "https" { NSWorkspace.shared.open(url) }
        }
    }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.beginSheetModal(for: window) { response in completionHandler(response == .OK ? panel.urls : nil) }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }
}
let application = NSApplication.shared
let delegate = ChatApp()
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
