import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UINavigationController(rootViewController: ViewController())
        window.makeKeyAndVisible()
        self.window = window
        return true
    }
}

final class ViewController: UIViewController {

    private let server = WSServer()
    private let capture = ScreenCapture()
    private var encoder: H264Encoder?

    private let statusLabel = UILabel()
    private let urlLabel = UILabel()
    private let statLabel = UILabel()
    private let startButton = UIButton(type: .system)
    private let logView = UITextView()
    private let touchDot = UIView()

    private var running = false
    private var frameCount = 0
    private var bytesSent = 0
    private var startedAt = Date()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "车机桥"
        view.backgroundColor = .systemBackground
        buildUI()
        wire()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if running { stopAll() }
    }

    // MARK: - UI

    private func buildUI() {
        statusLabel.text = "未启动"
        statusLabel.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        statusLabel.textAlignment = .center

        urlLabel.text = "—"
        urlLabel.font = .monospacedSystemFont(ofSize: 20, weight: .bold)
        urlLabel.textAlignment = .center
        urlLabel.numberOfLines = 2
        urlLabel.adjustsFontSizeToFitWidth = true
        urlLabel.minimumScaleFactor = 0.6

        statLabel.text = "码流 0 帧 / 0.0 MB"
        statLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        statLabel.textColor = .secondaryLabel
        statLabel.textAlignment = .center

        startButton.setTitle("开始广播", for: .normal)
        startButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        startButton.backgroundColor = .systemBlue
        startButton.setTitleColor(.white, for: .normal)
        startButton.layer.cornerRadius = 12
        startButton.translatesAutoresizingMaskIntoConstraints = false
        startButton.heightAnchor.constraint(equalToConstant: 50).isActive = true

        logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.backgroundColor = .secondarySystemBackground
        logView.layer.cornerRadius = 10
        logView.isEditable = false
        logView.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)

        touchDot.backgroundColor = .systemRed.withAlphaComponent(0.75)
        touchDot.layer.cornerRadius = 14
        touchDot.frame = CGRect(x: 0, y: 0, width: 28, height: 28)
        touchDot.isHidden = true
        view.addSubview(touchDot)

        let stack = UIStackView(arrangedSubviews: [statusLabel, urlLabel, statLabel, startButton, logView])
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            logView.heightAnchor.constraint(greaterThanOrEqualToConstant: 160)
        ])

        startButton.addTarget(self, action: #selector(toggle), for: .touchUpInside)

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.refreshStats() }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func wire() {
        server.onEvent = { [weak self] event in
            DispatchQueue.main.async { self?.handle(event) }
        }
        capture.onPixelBuffer = { [weak self] pb, pts in
            guard let self else { return }
            if self.encoder == nil { self.makeEncoder(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb)) }
            self.encoder?.encode(pixelBuffer: pb, ptsUs: pts)
        }
        capture.onLog = { [weak self] msg in
            DispatchQueue.main.async { self?.log(msg) }
        }
    }

    private func makeEncoder(width: Int, height: Int) {
        // 降到 720p 以内，控制车机浏览器解码压力
        let maxWidth: Int32 = 720
        let w = Int32(width)
        let h = Int32(height)
        let scale = min(1.0, Double(maxWidth) / Double(w))
        let tw = Int32(Double(w) * scale / 2) * 2
        let th = Int32(Double(h) * scale / 2) * 2

        let enc = H264Encoder(width: tw, height: th, fps: 30, bitrate: 6_000_000)
        enc.onLog = { [weak self] msg in DispatchQueue.main.async { self?.log(msg) } }
        enc.onNal = { [weak self] data, pts, key in
            guard let self else { return }
            self.frameCount += 1
            self.bytesSent += data.count
            self.server.broadcastVideo(data, ptsUs: pts, key: key)
        }
        if enc.setup() {
            encoder = enc
            let codec = "avc1.4D401F"
            server.setHello("{\"type\":\"hello\",\"width\":\(tw),\"height\":\(th),\"codec\":\"\(codec)\",\"fps\":30}")
        } else {
            log("编码器初始化失败")
        }
    }

    // MARK: - 事件

    private func handle(_ event: WSServer.Event) {
        switch event {
        case .listening(let port):
            statusLabel.text = "服务运行中 · 端口 \(port)"
            urlLabel.text = "http://\(Self.localIPv4() ?? "127.0.0.1"):\(port)/"
            startedAt = Date()
        case .stop:
            statusLabel.text = "已停止"
            urlLabel.text = "—"
        case .clientCount(let n):
            statLabel.text = "车机连接 \(n) · 码流 \(frameCount) 帧 / \(String(format: "%.1f", Double(bytesSent) / 1_048_576)) MB"
        case .touch(let contacts):
            guard let c = contacts.first else { return }
            touchDot.isHidden = !c.pressed
            let x = CGFloat(c.x) * view.bounds.width
            let y = CGFloat(c.y) * view.bounds.height
            touchDot.center = CGPoint(x: x, y: y)
            log(String(format: "触控 (%.3f, %.3f) %@", c.x, c.y, c.pressed ? "按下" : "抬起"))
        case .key(let code, let down):
            log("按键 code=\(code) \(down ? "down" : "up")")
        case .log(let msg):
            log(msg)
        }
    }

    private func refreshStats() {
        guard running else { return }
        let secs = max(1, Int(Date().timeIntervalSince(startedAt)))
        let fps = frameCount / secs
        let n = statLabel.text?.components(separatedBy: " · ").first ?? "车机连接 0"
        statLabel.text = "\(n) · \(fps) fps · \(frameCount) 帧 / \(String(format: "%.1f", Double(bytesSent) / 1_048_576)) MB"
    }

    private func log(_ message: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let line = "[\(f.string(from: Date()))] \(message)\n"
        logView.text = (logView.text ?? "") + line
        let end = logView.text.count
        logView.scrollRangeToVisible(NSRange(location: max(0, end - 1), length: 1))
    }

    // MARK: - 控制

    @objc private func toggle() {
        running ? stopAll() : startAll()
    }

    private func startAll() {
        frameCount = 0
        bytesSent = 0
        server.start(port: 6975)
        capture.start()
        running = true
        startButton.setTitle("停止广播", for: .normal)
        startButton.backgroundColor = .systemRed
        log("开始广播，车机浏览器打开上面的地址")
    }

    private func stopAll() {
        running = false
        capture.stop()
        encoder?.teardown()
        encoder = nil
        server.stop()
        startButton.setTitle("开始广播", for: .normal)
        startButton.backgroundColor = .systemBlue
        log("已停止")
    }

    // MARK: - 网络

    static func localIPv4() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard ifa.ifa_addr?.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name == "en0" || name == "en1" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(ifa.ifa_addr.pointee.sa_len)
            if getnameinfo(ifa.ifa_addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if !ip.hasPrefix("169.254") && ip != "127.0.0.1" { address = ip }
            }
        }
        return address
    }
}
