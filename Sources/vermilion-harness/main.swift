// 只在 Linux 上测试用：代替 VermilionApp，把真正的 WebKit 页面接到 VermilionCore。
// 标准输入每行一条 JSON：{"open":ID} {"message":"网页消息"} {"poll":true} {"file":1} {"unlock":true} {"hold":true} {"send":"总体意见"} {"approve":0} {"reopen":0} {"end":true} {"finish":"approved","comment":""}
// 标准输出每行一条：{"function":…,"argument":…} 或 {"done":true} 或 {"error":…}
import Foundation
import VermilionCore

struct Command: Decodable {
    var open: String?, message: String?, messages: String?, poll: Bool?, file: Int?, unlock: Bool?
    var finish: Outcome?, comment: String?, hold: Bool?, send: String?, approve: Int?, reopen: Int?, end: Bool?
}

func reply(_ object: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: object)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

let store = SessionStore.standard()
var review: OpenReview?
while let line = readLine() {
    do {
        let command = try JSONDecoder().decode(Command.self, from: Data(line.utf8))
        var call: WebCall?
        if let id = command.open {
            review = OpenReview(session: try store.session(id: id), store: store, showing: review?.current.path)
            call = try review!.current.load(force: true)
        } else if let json = command.message {
            guard let message = WebMessage.decode(json) else { throw VermilionError.system("看不懂的消息：\(json.prefix(200))") }
            call = try review?.handle(message)
        } else if let json = command.messages {
            for message in WebMessage.decodeList(json)! { call = try review?.handle(message) }
        } else if let file = command.file {
            review?.select(file)
            call = try review?.current.load(force: true)
        } else if command.unlock == true {
            review?.unlock()
            call = try review?.current.load(force: true)
        } else if command.poll == true, let review {
            call = try review.current.load()
            review.checkChanges()
            if review.refreshReplies(), call == nil { call = try review.current.items() }
        } else if let hold = command.hold {
            review?.sendsImmediately = !hold
        } else if let text = command.send {
            try review?.sendHeld(in: review?.index, overall: text)
            call = try review?.current.items()
        } else if let file = command.approve {
            try review?.approve(file)
            call = try review?.current.load(force: true)
        } else if let file = command.reopen {
            try review?.reopen(file)
            call = try review?.current.load(force: true)
        } else if command.end == true {
            try review?.end()
            call = try review?.current.load(force: true)
        } else if let outcome = command.finish {
            try review?.setOverallComment(command.comment ?? "")
            try review?.finish(outcome)
            call = try review?.current.load(force: true)
        }
        if let call { reply(["function": call.function, "argument": call.argument]) } else { reply(["done": true]) }
    } catch { reply(["error": "\(error)"]) }
}
