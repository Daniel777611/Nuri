"""Stage an isolated keyboard-height probe. Arguments: native-ios, fresh work directory."""
import subprocess, sys, pathlib, hashlib,json
P=pathlib.Path
n,w=map(P,sys.argv[1:])
kit=P(__file__).resolve().parent
subprocess.run([sys.executable,'-B',str(kit/'notice-kit'/'stage.py'),str(n),str(w)],check=True)
d=w/'src/Alpha'
def patch(file,old,new):
 p=d/file
 s=p.read_text()
 assert s.count(old)==1,old
 p.write_text(s.replace(old,new))
proj=w/'src/Alpha.xcodeproj/project.pbxproj'
proj.write_text(proj.read_text().replace('qa.notice1181','qa.viewport1181'))
patch('AlphaAPI.swift','"language": "en"','"language": "zh-Hans"')
patch('AlphaSession.swift','if NoticeFixture.noAI {','if !NoticeFixture.noAI {')
patch('AlphaChat.swift', '            .coordinateSpace(name: "alpha0-chat")',r'''            .coordinateSpace(name: "alpha0-chat")
            .task(id: model.sessionID) {
                guard model.sessionID == NoticeFixture.sid else { return }
                draft = "最近"
                editorFocused = true
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                for extra in [0, 260, 326] {
                    for multiline in [false,true] {
                        Viewport.extra = CGFloat(extra)
                        draft = multiline ? "最近\n第二行\n第三行" : "最近"
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        guard !Task.isCancelled else { return }
                        Viewport.record(multiline, focus:editorFocused)
                    }
                }
            }''')
patch('AlphaChat.swift','    var body: some View {\n        GeometryReader { chat in','''    @State private var testInset: CGFloat = 0
    var body: some View {
        GeometryReader { chat in''')
patch('AlphaChat.swift','            .coordinateSpace(name: "alpha0-chat")','''            .coordinateSpace(name: "alpha0-chat")
            .background(Viewport.bounds(0))''')
patch('AlphaChat.swift','                        Viewport.extra = CGFloat(extra)','''                        Viewport.extra = CGFloat(extra)
                        testInset = CGFloat(extra)''')
patch('AlphaChat.swift','        .background { if push != nil { ForYouBackdrop', '''        .safeAreaInset(edge:.bottom,spacing:0) { Color.gray.opacity(0.15).frame(height:testInset) }
        .background { if push != nil { ForYouBackdrop''')
patch('AlphaChat.swift','        .accessibilityIdentifier("alpha-chat-keyboard-done")','''        .accessibilityIdentifier("alpha-chat-keyboard-done")
        .background(Viewport.bounds(1))''')
patch('AlphaChat.swift','        .accessibilityIdentifier("alpha0-chat-composer-row")','''        .accessibilityIdentifier("alpha0-chat-composer-row")
        .background(Viewport.bounds(2))''')
p=d/'AlphaChat.swift'
p.write_text(p.read_text()+r'''
@MainActor private enum Viewport {
    static var extra: CGFloat = 0
    static var frames = [Int:CGRect]()
    static var log = ""
    static func bounds(_ key:Int) -> some View {
        GeometryReader { g in
            let frame = g.frame(in:.global)
            Color.clear.task(id: frame) { @MainActor in frames[key] = frame }
        }
    }
    static func record(_ multi:Bool, focus:Bool) {
        guard let root=frames[0],let button=frames[1],let row=frames[2] else { return }
        let stamp = CommandLine.arguments.last!
        guard UUID(uuidString:stamp) != nil else { return }
        log += "\(extra) \(multi) \(focus) \(root.maxY) \(button.minY) \(button.maxY) \(row.minY) \(row.maxY)\n"
        let url = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent(stamp)
        try? log.write(to:url, atomically:true,encoding:.utf8)
    }
}
''')
(w/'viewport.json').write_text(json.dumps({p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in d.glob('*.swift')},sort_keys=True))
