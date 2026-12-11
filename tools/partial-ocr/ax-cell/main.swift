import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let w = NSWindow(contentRect:NSRect(x:120,y:150,width:420,height:95),styleMask:[.titled],backing:.buffered,defer:false)
w.title="Rearview AX local fixture"
let cells = ["設計","試験"].enumerated().map { i,t -> NSTextField in
    let field=NSTextField(string:t)
    field.frame=NSRect(x:10+i*200,y:35,width:185,height:30)
    w.contentView!.addSubview(field)
    return field
}
w.orderFrontRegardless()
let path=CommandLine.arguments[1]
Timer.scheduledTimer(withTimeInterval:0.05,repeats:true) { _ in
 if let value=try? String(contentsOfFile:path,encoding:.utf8), value != cells[0].stringValue {
    cells[0].stringValue=value
    w.displayIfNeeded()
 }
}
app.run()
