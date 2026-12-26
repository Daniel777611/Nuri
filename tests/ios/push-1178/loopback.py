"""Local transport smoke test. No server checkout, no account or outside requests.
Usage: python3 loopback.py /path/to/native-ios/Alpha
"""
import http.server, json, pathlib, subprocess, sys, tempfile, threading
P=pathlib.Path
app=P(sys.argv[1])
integration=(app/'AlphaPushIntegration.swift').read_text()
chat=(app/'AlphaChat.swift').read_text()
parts = integration[integration.index("struct PushEdition:"):integration.index("#if !NURI_PUBLIC\nstruct PushFeedbackClient")]
branch = chat[chat.index("private struct PushBranchHistory:"):chat.index("private struct PushStopResponse:")]
client='''import Foundation
struct AlphaChatMessage: Decodable {}
''' + parts + branch + r'''
@main
struct Test {
    static func main() async throws {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.connectionProxyDictionary = [:]
        let session = URLSession(configuration: c)
        defer { session.invalidateAndCancel() }
        let root = "http://127.0.0.1:" + CommandLine.arguments[1]
        let link = PushContentLink(kind:"learning_card", item_id:"sample", recommendation_id:"rec_000000000000000000000000",
            content_category:"featured", prepared_content_set_id:"pcs_000000000000000000000000", locale:"en",
            template:"U2", content_id:"post", content_version:"rev-2")
        var noSet = link
        noSet.prepared_content_set_id = ""
        precondition(noSet.parameters["prepared_content_set_id"] == nil)
        precondition(link.parameters["prepared_content_set_id"] == link.prepared_content_set_id)
        for path in ["aligned","stale","changed","missing","mismatch","legacy"] {
            var request = URLRequest(url: URL(string: root + "/" + path)!)
            request.httpMethod = "POST"
            request.httpBody = try JSONEncoder().encode(link.parameters)
            let (data, response) = try await session.data(for: request)
            precondition((response as? HTTPURLResponse)?.statusCode == 200)
            let result = try JSONDecoder().decode(PushBranchHistory.self, from:data)
            let eligible = result.resolvedReference.map(link.accepts) ?? false
            precondition(eligible == (path == "aligned"))
            if path == "legacy" {
                var legacy = link
                legacy.content_id = nil
                legacy.content_version = nil
                precondition(legacy.accepts(result.resolvedReference!))
            }
            print("PASS loopback branch", path)
        }
        var request = URLRequest(url: URL(string: root + "/save")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(PushFeedbackRequest(link:link,action:"save",revision:0,reasons:nil))
        let (data, response) = try await session.data(for: request)
        precondition((response as? HTTPURLResponse)?.statusCode == 200)
        let saved = try JSONDecoder().decode(PushFeedbackRecord.self, from:data)
        precondition(saved.saved && link.accepts(saved.link) && saved.revision == 1)
        let save = PushFeedbackRequest(link:link,action:"save",revision:0,reasons:nil)
        precondition(save.accepts(saved))
        var json = try JSONSerialization.jsonObject(with:data) as! [String:Any]
        json["content_version"]="rev-1"
        let old = try JSONDecoder().decode(PushFeedbackRecord.self,from:JSONSerialization.data(withJSONObject:json))
        precondition(!save.accepts(old))
        json["saved"]=false
        json["revision"]=2
        let removed = try JSONDecoder().decode(PushFeedbackRecord.self,from:JSONSerialization.data(withJSONObject:json))
        let unsave = PushFeedbackRequest(link:link,action:"unsave",revision:1,reasons:nil)
        precondition(unsave.accepts(removed) && !unsave.accepts(saved))
        print("PASS loopback feedback and prepared content set")
        print("PASS local saved revision transitions")
    }
}
'''
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def do_POST(self):
        row=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.headers.get('Authorization') is None
        assert row.get("prepared_content_set_id")=="pcs_"+"0"*24
        assert set(row) <= {"kind","item_id","recommendation_id","content_category","prepared_content_set_id","locale","action","expected_revision","client_event_id"}
        if self.path=="/save":
            assert row["action"]=="save" and row["expected_revision"]==0
            doc=dict(row,content_id="post",content_version="rev-2",saved=True,disliked=False,revision=1,template="U2")
        else:
            doc=dict(id="ab8c8d58-cf98-4764-8813-60dcc2aec6c4",title="sample",reference=row,messages=[])
            if self.path!="/legacy":doc.update(content_id="post",origin_version="rev-2")
            if self.path=="/stale":doc["origin_version"]="rev-1"
            if self.path=="/changed":doc["content_id"]="different"
            if self.path=="/missing":del doc["origin_version"]
            if self.path=="/mismatch":row.update(content_id="post",content_version="rev-1")
        payload=json.dumps(doc).encode()
        self.send_response(200)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
with tempfile.TemporaryDirectory() as temp:
    src=P(temp)/'client.swift'
    src.write_text(client)
    exe=P(temp)/'client'
    subprocess.run(['xcrun','swiftc','-parse-as-library',src,'-o',exe], check=True)
    with http.server.HTTPServer(('127.0.0.1',0),Handler) as server:
        t=threading.Thread(target=server.serve_forever,daemon=True)
        t.start()
        try:subprocess.run([exe,str(server.server_port)],check=True, timeout=30)
        finally:server.shutdown()
