// 只在 Linux 上测试用：代替 VermilionApp，把真正的 WebKit 页面接到 VermilionCore。
// 标准输入每行一条 JSON：{"open":ID} {"message":"网页消息"} {"poll":true} {"file":1} {"unlock":true} {"finish":"approved","comment":""}
// 标准输出每行一条：{"function":…,"argument":…} 或 {"done":true} 或 {"error":…}
import Foundation
import VermilionCore

struct Command: Decodable {
    var open: String?, message: String?, messages: String?, poll: Bool?, file: Int?, unlock: Bool?
    var finish: Outcome?, comment: String?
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
            call = try review?.current.handle(message)
        } else if let json = command.messages {
            for message in WebMessage.decodeList(json)! { call = try review?.current.handle(message) }
        } else if let file = command.file {
            review?.select(file)
            call = try review?.current.load(force: true)
        } else if command.unlock == true {
            review?.unlock()
            call = try review?.current.load(force: true)
        } else if command.poll == true, let review {
            call = try review.current.load()
            if call != nil { review.noteChange(review.index) }
            review.checkOthers()
        } else if let outcome = command.finish {
            try review?.setOverallComment(command.comment ?? "")
            try review?.finish(outcome)
            call = try review?.current.load(force: true)
        }
        if let call { reply(["function": call.function, "argument": call.argument]) } else { reply(["done": true]) }
    } catch { reply(["error": "\(error)"]) }
}
