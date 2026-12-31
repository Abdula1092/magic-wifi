import UIKit
import WebKit

/// WKWebView с локальным index.html + мост window.MagicBLE + полифил navigator.bluetooth.
/// Статус-бар и home indicator скрыты, экран не гаснет.
final class MagicViewController: UIViewController {

    private let ble = MagicBLE()
    private var webView: WKWebView!

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        config.allowsInlineMediaPlayback = true
        config.dataDetectorTypes = []
        config.websiteDataStore = .default()

        let ucc = config.userContentController
        let bootstrap = WKUserScript(source: MagicViewController.bootstrapJS,
                                     injectionTime: .atDocumentStart,
                                     forMainFrameOnly: true)
        ucc.addUserScript(bootstrap)
        ucc.add(self, contentWorld: .page, name: "magicBle")

        webView = WKWebView(frame: .zero, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.backgroundColor = .black
        webView.isOpaque = false
        webView.scrollView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.navigationDelegate = self
        view.addSubview(webView)

        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        ble.onState = { [weak self] state, detail in
            self?.emit("state", ["state": state, "detail": detail])
        }
        ble.onReply = { [weak self] text in
            self?.emit("reply", ["text": text])
        }

        loadLocalIndex()
    }

    private func loadLocalIndex() {
        guard let url = Bundle.main.url(forResource: "index", withExtension: "html") else {
            showFatal("index.html не найден в бандле")
            return
        }
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    private func showFatal(_ text: String) {
        let label = UILabel()
        label.text = text
        label.numberOfLines = 0
        label.textColor = .white
        label.font = .systemFont(ofSize: 15)
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)
        ])
    }

    private func emit(_ name: String, _ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        let js = "window.__magicBleEvent && window.__magicBleEvent('\(name)', \(json))"
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    /// JS-скрипт-шима: window.MagicBLE, полифилы navigator.bluetooth и navigator.vibrate.
    private static let bootstrapJS = """
    (function () {
      var cbs = [];
      var bleState = { state: 'idle', detail: '' };

      window.__magicBleCbs = cbs;
      window.__magicBleEvent = function (name, detail) {
        if (name === 'state') bleState = detail;
        cbs.forEach(function (cb) { try { cb(name, detail); } catch (e) {} });
      };

      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.magicBle;

      function post(msg) {
        if (!handler) return Promise.reject(new Error('bridge unavailable'));
        return handler.postMessage(msg);
      }

      // на iOS в WKWebView navigator.vibrate нет — шлём в нативный генератор
      try {
        Object.defineProperty(window.navigator, 'vibrate', {
          configurable: true,
          value: function () { post({ cmd: 'haptic', style: 'light' }); return true; }
        });
      } catch (e) {}

      var txListeners = [];
      var txNotify = false;
      var rxChar = null;
      var txChar = null;

      function makeChar(uuid, isTx) {
        return {
          uuid: uuid,
          writeValue: function (bytes) {
            var text = (typeof bytes === 'string') ? bytes : new TextDecoder().decode(bytes);
            return post({ cmd: 'bleWrite', text: text }).then(function (r) {
              if (!r || !r.ok) throw new Error((r && r.detail) || 'write failed');
              return true;
            });
          },
          addEventListener: function (type, cb) {
            if (isTx && type === 'characteristicvaluechanged') txListeners.push(cb);
          },
          startNotifications: function () {
            txNotify = true;
            return Promise.resolve(true);
          }
        };
      }

      var server = {
        getPrimaryService: function () {
          return Promise.resolve({
            getCharacteristic: function (uuid) {
              var u = String(uuid).toLowerCase();
              if (u === '6e400002-b5a3-f393-e0a9-e50e24dcca9e') {
                if (!rxChar) rxChar = makeChar(uuid, false);
                return Promise.resolve(rxChar);
              }
              if (u === '6e400003-b5a3-f393-e0a9-e50e24dcca9e') {
                if (!txChar) txChar = makeChar(uuid, true);
                return Promise.resolve(txChar);
              }
              return Promise.reject(new Error('unknown characteristic'));
            }
          });
        }
      };

      function makeDevice() {
        return {
          name: 'MagicWiFi-ESP32',
          addEventListener: function () {},
          gatt: {
            connect: function () {
              return new Promise(function (resolve, reject) {
                if (bleState.state === 'ready' || bleState.state === 'connected') {
                  resolve(server);
                  return;
                }
                var done = false;
                var timer = setTimeout(function () {
                  if (!done) { done = true; reject(new Error('timeout')); }
                }, 25000);
                cbs.push(function (name, detail) {
                  if (name === 'state' && (detail.state === 'ready' || detail.state === 'connected')) {
                    if (!done) { done = true; clearTimeout(timer); resolve(server); }
                  }
                  if (name === 'state' && detail.state === 'failed') {
                    if (!done) { done = true; clearTimeout(timer); reject(new Error(detail.detail || 'failed')); }
                  }
                });
              });
            }
          }
        };
      }

      // полифил Web Bluetooth
      try {
        Object.defineProperty(window.navigator, 'bluetooth', {
          configurable: true,
          value: {
            requestDevice: function () {
              return post({ cmd: 'bleScan' }).then(function () { return makeDevice(); });
            }
          }
        });
      } catch (e) {}

      // уведомления TX → события Web Bluetooth
      cbs.push(function (name, detail) {
        if (name === 'reply' && txChar && txNotify) {
          var bytes = new TextEncoder().encode(detail.text);
          txListeners.forEach(function (cb) {
            try { cb({ target: { value: bytes } }); } catch (e) {}
          });
        }
      });

      window.MagicBLE = {
        available: !!handler,
        send: function (cmd) { return post({ cmd: 'bleWrite', text: String(cmd) }); },
        status: function () { return post({ cmd: 'status' }); },
        onEvent: function (cb) { cbs.push(cb); }
      };
    })();
    """
}

// MARK: - WKScriptMessageHandlerWithReply

extension MagicViewController: WKScriptMessageHandlerWithReply {

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {

        guard let body = message.body as? [String: Any],
              let cmd = body["cmd"] as? String else {
            replyHandler(["ok": false, "error": "bad message"], nil)
            return
        }

        if cmd == "status" {
            replyHandler(ble.status(), nil)
            return
        }

        if cmd == "bleScan" || cmd == "scan" || cmd == "start" {
            ble.start()
            replyHandler(["ok": true, "detail": "scan started"], nil)
            return
        }

        if cmd == "bleWrite" {
            let text = body["text"] as? String ?? ""
            let (ok, detail) = ble.send(text)
            replyHandler(["ok": ok, "detail": detail], nil)
            return
        }

        if cmd == "haptic" {
            let style = body["style"] as? String ?? "light"
            DispatchQueue.main.async {
                if style == "heavy" {
                    UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                } else {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            }
            replyHandler(["ok": true], nil)
            return
        }

        if cmd == "openSettings" {
            openSystemSettings()
            replyHandler(["ok": true], nil)
            return
        }

        let (ok, detail) = ble.send(cmd)
        replyHandler(["ok": ok, "detail": detail], nil)
    }

    /// Попытка открыть системные Настройки (Wi-Fi на iOS 26+ не откроется, ниже — попробуем).
    private func openSystemSettings() {
        let candidates = ["App-Prefs:root=WIFI", "App-Prefs:root=WiFi", "App-Prefs:root", "prefs:root=WIFI"]
        for s in candidates {
            if let url = URL(string: s), UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                return
            }
        }
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }
}

// MARK: - WKNavigationDelegate

extension MagicViewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url, url.scheme == "file" || url.scheme == "about" {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }
}