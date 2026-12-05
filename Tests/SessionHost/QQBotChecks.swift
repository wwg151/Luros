import Foundation

func qqBotChecks() throws {
    func frame(_ json: String) throws -> QQBotTransport.Frame {
        try JSONDecoder().decode(QQBotTransport.Frame.self, from: Data(json.utf8))
    }
    let direct = try frame(#"{"op":0,"t":"C2C_MESSAGE_CREATE","s":7,"d":{"id":"m1","author":{"user_openid":"owner"},"content":"  你好  "}}"#)
    check(direct.privateMessage(from: "owner")?.text == "你好", "the bound QQ owner can send a private text")
    check(direct.privateMessage(from: "owner")?.id == "m1", "a QQ reply keeps the incoming message ID")
    check(direct.privateMessage(from: "other") == nil, "another QQ account cannot start a turn")
    let group = try frame(#"{"op":0,"t":"GROUP_AT_MESSAGE_CREATE","d":{"id":"m2","author":{"user_openid":"owner"},"content":"group"}}"#)
    check(group.privateMessage(from: "owner") == nil, "a QQ group cannot start a turn")
    check(group.privateMessage() == nil, "a QQ group cannot provide a pairing sender")
    check(direct.privateMessage()?.owner == "owner", "a pairing message carries the private sender's OpenID")
    let malformed = try frame(#"{"op":0,"t":"C2C_MESSAGE_CREATE","d":{"id":"m4","author":{"user_openid":"../other"},"content":"pair"}}"#)
    check(malformed.privateMessage() == nil, "a malformed private sender cannot pair")
    let bot = try frame(#"{"op":0,"t":"C2C_MESSAGE_CREATE","d":{"id":"m3","author":{"user_openid":"owner","bot":true},"content":"bot"}}"#)
    check(bot.privateMessage(from: "owner") == nil, "bot messages cannot start a turn")
    let control = try frame(#"{"op":9,"d":false}"#)
    check(control.op == 9, "a QQ gateway control frame need not carry an object")
    check(!QQBotTransport.validOwner("../other"), "QQ OpenIDs cannot change API paths")
    let chunks = QQBotTransport.replyChunks(String(repeating: "👩🏽‍💻", count: 6001))
    check(chunks.count == 4 && chunks.last?.last == "…", "long QQ replies are bounded and visibly truncated")
    check(chunks.first?.count == 1500, "QQ reply chunks keep composed characters intact")
}
