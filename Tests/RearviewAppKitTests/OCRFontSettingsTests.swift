#if DEBUG
import AppKit
import XCTest
@testable import Rearview

@MainActor final class OCRFontSettingsTests: XCTestCase {
    func testEngineFieldsRepaintExistingFrameAndPreserveSeparateValues() async throws {
        let defaults=UserDefaults.standard
        let keys=[OCRProvider.defaultsKey,OCRFontCorrection.key(.vision),OCRFontCorrection.key(.yomi)]
        let saved=keys.map {defaults.object(forKey:$0)}
        defer {for (key,value) in zip(keys,saved) {if let value {defaults.set(value,forKey:key)} else {defaults.removeObject(forKey:key)}}}
        OCRProvider.vision.save()
        defaults.set(100,forKey:OCRFontCorrection.key(.vision))
        defaults.set(100,forKey:OCRFontCorrection.key(.yomi))
        _ = NSApplication.shared
        let settings=SettingsWindowController()
        defer {settings.close()}
        let content=try XCTUnwrap(settings.window?.contentView)
        func views(_ view:NSView)->[NSView] {[view]+view.subviews.flatMap(views)}
        let category=try XCTUnwrap(views(content).compactMap{$0 as? NSButton}.first{$0.title==L10n.text("번역 및 인식")})
        category.performClick(nil)
        func correctionField() throws -> NSTextField {
            let label=try XCTUnwrap(views(content).compactMap{$0 as? NSTextField}.first{$0.stringValue==L10n.text("번역 글자 크기 보정")})
            let row=try XCTUnwrap(label.superview?.superview)
            return try XCTUnwrap(views(row).compactMap{$0 as? NSTextField}.first{$0.isEditable})
        }
        let popup=try XCTUnwrap(views(content).compactMap{$0 as? NSPopUpButton}.first{$0.itemTitles==OCRProviderChoice.allCases.map(\.title)})
        func select(_ provider:OCRProvider) throws {
            popup.selectItem(at:provider == .vision ? 0:1)
            let action=try XCTUnwrap(popup.action)
            XCTAssertTrue(popup.sendAction(action,to:popup.target))
        }
        func set(_ number:Int) throws {
            let field=try correctionField();field.integerValue=number
            let action=try XCTUnwrap(field.action)
            XCTAssertTrue(field.sendAction(action,to:field.target))
        }
        let bitmap=try XCTUnwrap(CGContext(data:nil,width:700,height:220,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        let image=try XCTUnwrap(bitmap.makeImage())
        let item=MirrorItem(id:UUID(),translatedText:"설정을 확인합니다",presentation:.translated,
            normalizedRect:CGRect(x:0.1,y:0.4,width:0.8,height:0.15),background:.lightBackground,foreground:.darkText)
        let view=NativeTranslationMirrorView(frame:CGRect(x:0,y:0,width:700,height:220))
        view.setRenderingActive(true)
        view.frameSnapshot=MirrorFrame(image:image,translatedItems:[item],frameID:1,ocrProvider:.vision)
        func height() throws -> CGFloat {try XCTUnwrap(view.renderedFragmentsForTesting(item.id).first).rect.height}
        let baseline=try height()
        var notifications=0
        settings.onFontCorrectionChange={notifications+=1;view.refreshFontCorrection()}
        try set(85)
        let deadline=ContinuousClock.now + .seconds(2)
        while try height()>=baseline*0.9,ContinuousClock.now<deadline {try await Task.sleep(for:.milliseconds(10))}
        let reduced=try height()
        XCTAssertLessThan(reduced,baseline*0.9)
        XCTAssertEqual(view.frameSnapshot?.frameID,1)
        try select(.yomi)
        XCTAssertEqual(try correctionField().integerValue,100)
        try set(125)
        try await Task.sleep(for:.milliseconds(30))
        XCTAssertEqual(try height(),reduced,accuracy:0.001,"An old Vision frame must keep its provider after the preference switches")
        XCTAssertEqual(OCRFontCorrection.percent(.vision),85)
        XCTAssertEqual(OCRFontCorrection.percent(.yomi),125)
        view.frameSnapshot=MirrorFrame(image:image,translatedItems:[item],frameID:2,ocrProvider:.yomi)
        XCTAssertGreaterThan(try height(),baseline*1.2)
        try select(.vision)
        XCTAssertEqual(try correctionField().integerValue,85)
        XCTAssertEqual(notifications,2)
        XCTAssertEqual(view.frameSnapshot?.frameID,2)
    }
}
#endif
