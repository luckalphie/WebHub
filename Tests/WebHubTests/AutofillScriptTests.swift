import WebKit
import XCTest
@testable import WebHub

final class AutofillScriptTests: XCTestCase {
    @MainActor
    func testPasswordSaveUsesInputValueWhenPageRewritesPasswordField() async throws {
        let observer = AutofillObserver()
        let world = WKContentWorld.world(name: "WebHub Autofill")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(observer, contentWorld: world, name: "autofill")
        configuration.userContentController.addUserScript(AutofillScript.make(host: "example.test"))

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        webView.navigationDelegate = observer
        webView.loadHTMLString("""
            <form onsubmit="event.preventDefault()">
                <input name="username" value="example">
                <input id="password" type="password">
                <button id="submit" type="submit">Sign in</button>
            </form>
            """, baseURL: URL(string: "https://example.test"))
        await fulfillment(of: [observer.pageLoaded], timeout: 5)

        let completed = expectation(description: "rewritten password submitted")
        observer.actionCompleted = completed
        _ = try await webView.callAsyncJavaScript("""
            window.__webhubFill('example', 'original-password');
            const field = document.getElementById('password');
            field.value = 'encrypted-password';
            field.dispatchEvent(new Event('input', { bubbles: true }));
            document.getElementById('submit').click();
            await new Promise(resolve => setTimeout(resolve, 0));
            window.webkit.messageHandlers.autofill.postMessage({ type: 'testComplete' });
            """, arguments: [:], in: nil, contentWorld: world)
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(observer.savedPassword, "original-password")
    }

    @MainActor
    func testPasswordSaveRequestedOncePerLoginAction() async throws {
        let observer = AutofillObserver()
        let world = WKContentWorld.world(name: "WebHub Autofill")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(observer, contentWorld: world, name: "autofill")
        configuration.userContentController.addUserScript(AutofillScript.make(host: "example.test"))

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        webView.navigationDelegate = observer
        webView.loadHTMLString("""
            <form onsubmit="event.preventDefault()">
                <input name="username" value="example">
                <input type="password" value="test-password">
                <button id="submit" type="submit">Sign in</button>
                <button id="button" type="button">Sign in with JavaScript</button>
            </form>
            """, baseURL: URL(string: "https://example.test"))
        await fulfillment(of: [observer.pageLoaded], timeout: 5)

        let actions = [
            "document.getElementById('submit').click()",
            "document.querySelector('form').requestSubmit()",
            "document.getElementById('button').click()",
            "document.getElementById('submit').click()"
        ]
        for action in actions {
            let completed = expectation(description: action)
            observer.actionCompleted = completed
            observer.saveRequests = 0
            _ = try await webView.callAsyncJavaScript("""
                \(action);
                await new Promise(resolve => setTimeout(resolve, 0));
                window.webkit.messageHandlers.autofill.postMessage({type: 'testComplete'});
                """, arguments: [:], in: nil, contentWorld: world)
            await fulfillment(of: [completed], timeout: 5)
            XCTAssertEqual(observer.saveRequests, 1, action)
        }
    }
}

private final class AutofillObserver: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let pageLoaded = XCTestExpectation(description: "Test form loaded")
    var actionCompleted: XCTestExpectation?
    var saveRequests = 0
    var savedPassword: String?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded.fulfill()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        if type == "saveCredential" {
            saveRequests += 1
            savedPassword = body["password"] as? String
        } else if type == "testComplete" {
            actionCompleted?.fulfill()
        }
    }
}
