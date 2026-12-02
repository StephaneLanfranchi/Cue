import Foundation
import SQLite3
@testable import Cue

@main
struct SkillRunTests {
    static func main() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var database: OpaquePointer?
        precondition(sqlite3_open(file.path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        func execute(_ sql: String) {
            precondition(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
        }
        execute("""
            CREATE TABLE turns(id TEXT,request_id INTEGER,agent TEXT,project TEXT,status TEXT,detail TEXT,tasks TEXT,
                               owner_pid INTEGER,receipt INTEGER,started REAL);
            CREATE TABLE skill_runs(turn_id TEXT,skill TEXT,expects_report INTEGER,report TEXT);
            INSERT INTO turns VALUES('a',42,'Codex','/demo','completed',NULL,'[]',1,0,1);
            INSERT INTO skill_runs VALUES('a','jade',0,NULL);
            """)
        let db = try ActivityDatabase(file: file)
        func runs() throws -> [SkillRun] { try SkillRun.read(db, project: "/demo", requests: [42]) }
        let legacy = try runs()
        precondition(legacy.count == 1 && legacy[0].observations.isEmpty)
        execute("""
            CREATE TABLE chat_turns(turn_id TEXT,parent INTEGER);
            CREATE TABLE chat_questions(turn_id TEXT,payload TEXT,response TEXT);
            INSERT INTO chat_turns VALUES('a',42);
            INSERT INTO chat_questions VALUES('a','{"title":"Quel lot ?"}','Lot B');
            """)
        let answered = try runs()
        precondition(answered[0].status == "answered")
        execute("""
            INSERT INTO turns VALUES('b',42,'Claude Code','/demo','completed',NULL,'[]',1,0,2);
            INSERT INTO skill_runs VALUES('b','jade',0,NULL);
            INSERT INTO chat_turns VALUES('b',42);
            INSERT INTO turns VALUES('c',42,'Codex','/demo','completed',NULL,
                '[{"id":"read","title":"Lire observations.txt","kind":"tool","status":"completed"}]',1,0,3);
            INSERT INTO skill_runs VALUES('c','jade',1,'{"level":"low","findings":[]}');
            INSERT INTO chat_turns VALUES('c',42);
            CREATE TABLE skill_observations(turn_id TEXT,skill TEXT,evidence TEXT,scope TEXT);
            INSERT INTO skill_observations VALUES('a','jade','read','project');
            INSERT INTO skill_observations VALUES('c','jade','read','project');
            INSERT INTO turns VALUES('d',42,'Codex','/demo','completed',NULL,'[]',1,0,4);
            INSERT INTO skill_observations VALUES('d','ambre','read','project');
            """)
        let result = try runs()
        precondition(result.count == 3)
        let resumed = result[0]
        precondition(resumed.selected && resumed.id == "a" && resumed.status == "completed")
        precondition(resumed.phases.map(\.id) == ["a", "c"])
        precondition(resumed.phases[0].response == "Lot B" && resumed.phases[0].question == "Quel lot ?")
        precondition(resumed.phases[1].tasks.first?.title == "Lire observations.txt")
        precondition(resumed.reportTurnID == "c" && resumed.observations.count == 1)
        precondition(result[1].selected && result[1].agent == "Claude Code")
        precondition(!result[2].selected && result[2].skill == "ambre" && result[2].observations.first?.scope == "project")
        print("Verified skill history, resume, replies, reports and origin.")
    }
}
