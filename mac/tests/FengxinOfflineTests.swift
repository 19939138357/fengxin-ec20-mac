// Run from the repository root on macOS:
// xcrun swiftc -swift-version 6 -D FENGXIN_MODEL_TESTS mac/app/Fengxin{Core,Mac}.swift mac/tests/FengxinOfflineTests.swift -o .build/fengxin-offline-tests
// .build/fengxin-offline-tests
import Foundation
import Observation
import Synchronization

// URLSession may invoke these overrides on different threads. The lock owns
// every mutable fixture value, including pending protocol instances. No request
// instance crosses an actor boundary and completion is delivered at most once.
private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    private struct Response: Sendable {
        let status: Int
        let data: Data
    }
    private struct State {
        var routes: [String: Response] = [:]
        var pending: [String: FixtureProtocol] = [:]
        var postCount = 0
    }
    private static let state = Mutex(State())

    static func respond(_ path: String, status: Int = 200, body: Any) {
        let response = Response(status: status, data: try! JSONSerialization.data(withJSONObject: body))
        state.withLock { $0.routes[path] = response }
    }
    static var posts: Int { state.withLock { $0.postCount } }
    static func hasPending(_ path: String) -> Bool { state.withLock { $0.pending[path] != nil } }
    static func finishPending(_ path: String, body: Any) {
        let response = Response(status: 200, data: try! JSONSerialization.data(withJSONObject: body))
        state.withLock { state in
            guard let pending = state.pending.removeValue(forKey: path) else {
                preconditionFailure("Missing pending request")
            }
            pending.finish(response)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.state.withLock { state in
            let path = request.url!.path
            if request.httpMethod == "POST" {
                state.postCount += 1
                precondition(["/api/sms", "/api/desktop/audio"].contains(path), "unexpected mutation")
                precondition(state.pending[path] == nil, "duplicate in-flight request")
                state.pending[path] = self
                return
            }
            guard let response = state.routes[path] else { fatalError("unexpected path: " + path) }
            finish(response)
        }
    }
    override func stopLoading() {
        Self.state.withLock { state in
            let path = request.url!.path
            if state.pending[path] === self { state.pending.removeValue(forKey: path) }
        }
    }
    private func finish(_ response: Response) {
        let reply = HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main private struct FengxinOfflineTests {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let directory = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent(".build/test-tmp/native-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        try Data(#"{"web_password":"fixture","web_listen":"127.0.0.1:7576"}"#.utf8)
            .write(to: directory.appendingPathComponent("config.json"))
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let model = AppModel(directory: directory, session: session)
        model.starting = false
        await model.loadLocal()
        let observedChanges = Mutex(0)
        withObservationTracking {
            _ = model.number
        } onChange: {
            observedChanges.withLock { $0 += 1 }
        }
        model.banner = "independent state"
        precondition(observedChanges.withLock { $0 } == 0, "unrelated changes invalidated number observation")
        model.number = "123"
        precondition(observedChanges.withLock { $0 } == 1, "number edit did not notify Observation")
        model.smsNumber = "456"
        model.smsText = "离线起草"
        model.persist()
        model.finishSavingDraft()

        FixtureProtocol.respond("/api/desktop/call", body: ["state":"idle"])
        FixtureProtocol.respond("/api/inbox", body: ["messages":[["id":"fixture", "number":"100", "text":"归档", "received_at":"2020-01-01T12:00:00Z", "historical":true]], "receiver":["ready":false, "error":"serial port closed"]])
        FixtureProtocol.respond("/api/notifications/events", body: [])
        FixtureProtocol.respond("/api/notifications/settings", body: ["enabled":false])
        func modem(connected: Bool, sim: String = "+CPIN: READY", registration: String = "", registered: Bool = false) {
            FixtureProtocol.respond("/api/status", body: ["desktop":true, "modem":[
                "connected":connected, "registered":registered, "sim":sim, "registration":registration,
                "signal":"+CSQ: 30,0", "last_updated":"2020-01-01T12:00:00Z", "operator":"fixture-operator"
            ]])
        }

        modem(connected: false, registered:true)
        await model.refresh(all: true)
        precondition(model.statusTitle == "未连接 EC20" && !model.canSend && !model.canDial)
        precondition(!model.simReady && !model.registered && model.updatedAt == nil && model.radioDetails.isEmpty)
        precondition(model.messages.count == 1 && model.receiverText.contains("本地记录"))
        await model.call("dial")
        await model.sendSMS()
        precondition(FixtureProtocol.posts == 0 && model.local.records.isEmpty && model.smsText == "离线起草")
        let reopened = AppModel(directory: directory, session: session)
        await reopened.loadLocal()
        precondition(reopened.number == "123" && reopened.smsNumber == "456" && reopened.smsText == "离线起草")

        modem(connected: true, sim:"+CPIN: NOT READY", registered:true)
        await model.refresh()
        precondition(model.statusTitle == "SIM 未就绪" && !model.canSend)
        modem(connected: true, registration:"+CREG: 0,0\n+CEREG: 2,2")
        await model.refresh()
        precondition(model.statusTitle == "正在搜网" && !model.canSend)
        modem(connected: true, registration:"+CREG: 0,3\n+CEREG: 2,0")
        await model.refresh()
        precondition(model.statusTitle == "网络拒绝注册" && !model.canSend)
        modem(connected: true)
        await model.refresh()
        precondition(model.statusTitle == "尚未注册网络" && !model.canSend)

        modem(connected: true, sim:"AT+CPIN?\r\n+CPIN: READY\r\nOK", registration:"+CREG: 0,1\r\nOK\r\n+CEREG: 2,1,\"1234\"", registered: true)
        model.input = "Mic"; model.inputs = [AudioDevice(name: "Mic", sampleRate: 8000)]
        model.output = "Speaker"; model.outputs = [AudioDevice(name: "Speaker", sampleRate: 8000)]
        model.audioSaved = true
        FixtureProtocol.respond("/api/inbox", status: 500, body: [:])
        FixtureProtocol.respond("/api/notifications/events", status: 500, body: [:])
        FixtureProtocol.respond("/api/notifications/settings", status: 500, body: [:])
        await model.refresh(all: true)
        precondition(model.statusTitle == "网络已注册" && model.canDial && model.canSend)
        precondition(model.messages.count == 1 && model.receiverText.contains("刷新失败"))
        precondition(!model.eventsError.isEmpty && !model.mailStatusKnown)
        FixtureProtocol.respond("/api/desktop/call", status: 500, body: [:])
        await model.refresh(all: true)
        precondition(!model.canDial && model.canSend && model.serviceReady)

        let submission = Task { await model.sendSMS() }
        for _ in 0..<200 where !FixtureProtocol.hasPending("/api/sms") {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(FixtureProtocol.hasPending("/api/sms"), "mock submit was never reached")
        model.smsText = "随后编辑的另一份草稿"
        model.smsNumber = "789"
        model.persist()
        FixtureProtocol.finishPending("/api/sms", body: ["state":"submitted"])
        await submission.value
        precondition(model.local.records.first?.text == "离线起草" && model.local.records.first?.result == "模组已受理")
        precondition(model.smsText == "随后编辑的另一份草稿" && model.smsNumber == "789")
        precondition(FixtureProtocol.posts == 1)

        let contactChanges = Mutex(0)
        withObservationTracking {
            _ = model.local.contacts.count
        } onChange: {
            contactChanges.withLock { $0 += 1 }
        }
        model.addContact()
        precondition(contactChanges.withLock { $0 } == 1, "nested local contacts did not notify Observation")

        let audioSave = Task { await model.saveAudio() }
        for _ in 0..<200 where !FixtureProtocol.hasPending("/api/desktop/audio") {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(FixtureProtocol.hasPending("/api/desktop/audio"))
        precondition(model.savingAudio && !model.audioReady && !model.canDial)
        await model.saveAudio()
        precondition(FixtureProtocol.posts == 2, "duplicate audio save submitted")
        model.input = "A newly chosen microphone"
        model.inputs.append(AudioDevice(name: model.input, sampleRate: 8000))
        FixtureProtocol.finishPending("/api/desktop/audio", body: ["saved":true])
        await audioSave.value
        precondition(!model.audioSaved && !model.audioReady, "stale save confirmed the new selection")

        FixtureProtocol.respond("/api/status", status: 503, body: [:])
        await model.refresh(all: true)
        precondition(!model.canSend && !model.canDial && model.statusTitle == "本地服务未连接")
        precondition(model.updatedAt == nil && model.radioDetails.isEmpty && model.messages.count == 1)
        model.finishSavingDraft()
        print("PASS Swift 6 Observation, offline state, registration, archive, action gates, partial failures, draft persistence and concurrent audio selection")
    }
}
