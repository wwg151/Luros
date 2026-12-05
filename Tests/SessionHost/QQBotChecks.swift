import Foundation
import LurosProtocol

func qqBotChecks() throws {
    let copilot = AgentAccount(provider: .githubCopilot, method: .deviceCode, signedIn: false, models: ["default"])
    let noModels = AgentAccount(provider: .openAICompatible, method: .apiKey, signedIn: true, models: [])
    let signedIn = AgentAccount(provider: .openAI, method: .apiKey, signedIn: true,
                                models: ["", "example-model"], storeID: "openai-api-key#2")
    check(QQChannel.firstSignedInModel([copilot, noModels, signedIn]) ==
          AgentModelSelection(provider: .openAI, model: "example-model", accountID: "openai-api-key#2"),
          "QQ falls back to a signed-in model and preserves its account")
    check(QQChannel.firstSignedInModel([copilot, noModels]) == nil,
          "QQ cannot fall back to an unsigned account or one without models")

    func frame(_ json: String) throws -> QQBotTransport.Frame {
        try JSONDecoder().decode(QQBotTransport.Frame.self, from: Data(json.utf8))
    }
    let direct = try frame(#"{"op":0,"t":"C2C_MESSAGE_CREATE","s":7,"d":{"id":"m1","author":{"user_openid":"owner"},"content":"  你好  "}}"#)
    check(direct.privateMessage(from: "owner")?.text == "你好", "the bound QQ owner can send a private text")
    check(direct.privateMessage(from: "owner")?.id == "m1", "a QQ reply keeps the incoming message ID")
    check(direct.privateMessage(from: "other") == nil, "another QQ account is not the bound sender")
    check(QQChannel.allowsDM(from: "owner", owner: "owner", unpaired: false),
          "disabling unpaired DMs keeps the paired account authorized")
    check(!QQChannel.allowsDM(from: "guest", owner: "owner", unpaired: nil),
          "old QQ records do not admit unpaired senders")
    check(!QQChannel.allowsDM(from: "guest", owner: nil, unpaired: false),
          "a manually connected bot still needs pairing by default")
    check(QQChannel.allowsDM(from: "guest", owner: nil, unpaired: true),
          "opt-in permits a private sender before the bot has an owner")
    check(QQChannel.allowsDM(from: "guest", owner: "owner", unpaired: true),
          "opt-in also admits a separate sender when a paired owner exists")
    let oldState = try JSONDecoder().decode(ChannelState.self, from: Data(#"{"kind":"qqClawBot","phase":"off","enabled":false,"approvalMode":"confirm","listening":false}"#.utf8))
    check(oldState.qqAllowsUnpairedDMs == nil, "old hosts need not send the QQ DM policy")
    let request = ChannelConfigureRequest(kind: .qqClawBot, qqAllowsUnpairedDMs: false)
    let roundTrip = try JSONDecoder().decode(ChannelConfigureRequest.self, from: JSONEncoder().encode(request))
    check(roundTrip.kind == .qqClawBot && roundTrip.qqAllowsUnpairedDMs == false,
          "an explicit off request survives encoding and is scoped to QQ")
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
