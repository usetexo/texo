import CoreGraphics
import Foundation
import Testing
@testable import TexoCore

@Suite struct AgentComputerTests {
    private func decode(_ json: String) throws -> AgentComputerCommand {
        try AgentComputerCommand.decode(Data(json.utf8))
    }
    @Test func validatesWholeBatchBeforeInput() throws {
        _ = try decode(#"{"action":"act","pid":4,"observation_id":"one","steps":[{"type":"text","text":"中文🐰"},{"type":"key","key":"a","modifiers":["command"]},{"type":"drag","x":10,"y":20,"to_x":30,"to_y":40}]}"#)
        for json in [
            #"{"action":"act","pid":4,"steps":[{"type":"text","text":"unsafe"}]}"#,
            #"{"action":"act","pid":4,"observation_id":"one","steps":[{"type":"click"}]}"#,
            #"{"action":"act","pid":4,"observation_id":"one","steps":[{"type":"text","text":"first"},{"type":"key","key":"unknown"}]}"#,
            #"{"action":"act","pid":4,"observation_id":"one","steps":[{"type":"wait","ms":6000},{"type":"drag","x":1,"y":1,"to_x":2,"to_y":2,"ms":5000}]}"#,
            #"{"action":"activate","pid":0}"#,
            #"{"action":"act","pid":4,"observation_id":"one","steps":[{"type":"scroll","x":1,"y":1,"dy":-2001}]}"#
        ] {
            #expect(throws: (any Error).self) { try decode(json) }
        }
    }
    @Test func mapsRetinaAndNegativeDisplayOrigins() throws {
        let snapshot = AgentComputerObservation(id:"one", displayID:2,
            bounds:CGRect(x:-1920,y:-200,width:1920,height:1080), pixelWidth:3840,pixelHeight:2160,pid:4,captured:Date())
        #expect(try snapshot.point(x:1920,y:1080) == CGPoint(x:-960,y:340))
        #expect(try snapshot.point(x:0,y:0) == CGPoint(x:-1920,y:-200))
        for (x, y) in [(3840.0,0.0),(-1,0),(0,2160),(Double.nan,0),(0,Double.infinity)] {
            #expect(throws: (any Error).self) { try snapshot.point(x:x,y:y) }
        }
    }
    @Test func observationCannotSurviveTargetOrDisplayChanges() {
        let now = Date()
        let rect = CGRect(x:0,y:0,width:1280,height:720)
        let snapshot = AgentComputerObservation(id:"one",displayID:1,bounds:rect,pixelWidth:1280,pixelHeight:720,pid:4,captured:now)
        #expect(snapshot.matches(id:"one",pid:4,now:now,displayBounds:rect))
        #expect(!snapshot.matches(id:"old",pid:4,now:now,displayBounds:rect))
        #expect(!snapshot.matches(id:"one",pid:5,now:now,displayBounds:rect))
        #expect(!snapshot.matches(id:"one",pid:4,now:now.addingTimeInterval(61),displayBounds:rect))
        #expect(!snapshot.matches(id:"one",pid:4,now:now.addingTimeInterval(-1),displayBounds:rect))
        #expect(!snapshot.matches(id:"one",pid:4,now:now,displayBounds:CGRect(x:1,y:0,width:1280,height:720)))
    }
}
