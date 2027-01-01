import Foundation
import Testing
@testable import MoMoAgentClient

struct SpaceModelsTests {
    @Test func decodeSpaceSnapshotAndCanonicalIDs() throws {
        let json = """
        {
          "items": [
            {
              "id": "att:11111111-2222-3333-4444-555555555555",
              "item_type": "html",
              "badge": "交互页",
              "source": "momo",
              "title": "首尔周六不折返行程卡",
              "excerpt": "含布丁狗咖啡与圣水洞路线",
              "preview_lines": ["10:30 布丁狗咖啡", "13:30 圣水洞"],
              "starred": true,
              "created_at": 1735732800.0,
              "message_id": "asst-1",
              "attachment": {
                "id": "11111111-2222-3333-4444-555555555555",
                "name": "首尔周六不折返行程卡.html",
                "kind": "document",
                "media_type": "text/html",
                "byte_count": 4096,
                "asset_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
              },
              "is_chat_snippet": false
            }
          ],
          "starred_ids": ["att:11111111-2222-3333-4444-555555555555"],
          "server_ts": 1735732810.5
        }
        """
        let snapshot = try JSONDecoder().decode(SpaceSnapshot.self, from: Data(json.utf8))
        #expect(snapshot.items.count == 1)
        #expect(snapshot.items[0].itemType == .html)
        #expect(snapshot.items[0].previewLines == ["10:30 布丁狗咖啡", "13:30 圣水洞"])
        #expect(snapshot.items[0].attachment?.displayTitleWithoutExtension == "首尔周六不折返行程卡")
        #expect(snapshot.starredIDs == ["att:11111111-2222-3333-4444-555555555555"])

        let uuid = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        #expect(SpaceItem.attachmentItemID(for: uuid) == "att:11111111-2222-3333-4444-555555555555")
        #expect(SpaceItem.messageItemID(for: "11111111-2222-3333-4444-555555555555:user") == "msg:user-11111111-2222-3333-4444-555555555555")
        #expect(ConversationDomainResource(rawValue: "space") == .space)
    }

    @Test func decodeProfilePreferencesDocument() throws {
        let json = """
        {
          "path": "PROACTIVE_PREFERENCES.md",
          "content": "# 偏好\\n- 极简直接",
          "updated_at": 1735732800.0,
          "companion_days": 68,
          "memory_count": 40,
          "is_default": false
        }
        """
        let doc = try JSONDecoder().decode(ProfilePreferencesDocument.self, from: Data(json.utf8))
        #expect(doc.path == "PROACTIVE_PREFERENCES.md")
        #expect(doc.companionDays == 68)
        #expect(doc.memoryCount == 40)
        #expect(!doc.isDefault)
    }
}
