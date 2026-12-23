#!/bin/bash
set -euo pipefail
cd "$1/Alpha"
{
echo 'import Foundation
enum AlphaAPIError: Error { case invalidResponse }'
sed -n '/^struct AlphaFriendCopy {/,/^}/p' AlphaCommunityFriends.swift
sed -n '/^private struct AlphaBottleBatch: Encodable {/,/^}/p; /^private struct AlphaBottleParent: Decodable {/,/^}/p; /^private struct AlphaBottleQuestion: Decodable, Identifiable {/,/^}/p; /^private struct AlphaBottleReceipt: Decodable {/,/^}/p' AlphaCommunity.swift
cat <<'EOF'
private func run() throws {
    func sample(_ mine: Bool, _ show: Bool) throws -> AlphaBottleQuestion {
        let raw: [String:Any] = ["question_id": UUID().uuidString, "body":"Test", "is_mine":mine, "anonymous":true,
            "reply_count":0, "status":"open", "version":2, "show_child_age":show, "child_age_months":17]
        return try JSONDecoder().decode(AlphaBottleQuestion.self, from:JSONSerialization.data(withJSONObject:raw))
    }
    let a = try sample(true,false), b = try sample(true,false)
    let x = try sample(false,true), y = try sample(false,false)
    let zh = AlphaFriendCopy(language:"zh-CN")
    precondition(x.ageLabel(zh) == "孩子年龄：1岁5个月" && y.ageLabel(zh) == nil)
    for state in ["waiting","expired","replied"] {
        let delivery = AlphaBottleReceipt(id:UUID().uuidString,state:state,version:1)
        precondition(delivery.allowsAnswer(to:x) == (state == "waiting") && !delivery.allowsAnswer(to:a))
    }
    precondition(!x.permits(.delete))
    let batch = AlphaBottleBatch(action:.close,questions:[a,b],selection:[a.id,b.id])!
    precondition(batch.items.allSatisfy { $0.expected_version == 2 } && batch.confirmed)
    let first = AlphaBottleBatch.Receipt.Entry(question_id:a.id,ok:true,status:"closed",version:3)
    let second = AlphaBottleBatch.Receipt.Entry(question_id:b.id,ok:false,status:nil,version:nil)
    let ok = try batch.acceptedVersions(.init(action:.close,results:[first,second],all_succeeded:false))
    precondition(ok == [a.id:3])
    for invalid: AlphaBottleBatch.Receipt in [
        .init(action:.delete,results:[first,second],all_succeeded:false),
        .init(action:.close,results:[first,first],all_succeeded:true),
        .init(action:.close,results:[first],all_succeeded:true),
        .init(action:.close,results:[first,second],all_succeeded:true)
    ] {
        do { _ = try batch.acceptedVersions(invalid); preconditionFailure("Incorrect receipt accepted") }
        catch AlphaAPIError.invalidResponse {}
    }
    let huge = try (1...51).map { _ in try sample(true,false) }
    precondition(AlphaBottleBatch(action:.delete,questions:huge,selection:Set(huge.map(\.id))) == nil)
    print("PASS bottle receipts, ownership, age visibility, partial success and selection limits")
}
try run()
EOF
} | xcrun swift -

