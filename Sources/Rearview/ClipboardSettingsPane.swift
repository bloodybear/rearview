import AppKit

private extension ClipboardWindowPreferences.Zoom {
    var title: String {
        switch self {
        case .fixed: L10n.text("지정 배율로 시작")
        case .fit: L10n.text("창에 맞추기")
        case .session: L10n.text("창을 닫을 때까지 유지")
        case .remember: L10n.text("마지막 배율 기억")
        }
    }
}

private extension ClipboardWindowPreferences.Size {
    var title: String {
        switch self {
        case .content: L10n.text("내용에 맞추기")
        case .session: L10n.text("창을 닫을 때까지 유지")
        case .remember: L10n.text("마지막 창 크기 기억")
        }
    }
}

@MainActor
final class ClipboardSettingsPane: NSObject, NSTextFieldDelegate {
    typealias Preferences = ClipboardTranslationPreferences
    var onChange: ((Preferences) -> Void)?
    private let defaults: UserDefaults
    private weak var owner: SettingsWindowController?
    private var edits: [ObjectIdentifier: (inout Preferences) -> Void] = [:]
    private var updates: [(Preferences) -> Void] = []
    private let advanced = NSStackView()

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func sections(in owner: SettingsWindowController) -> [NSView] {
        self.owner = owner
        func row(_ title: String, _ detail: String, _ control: NSView) -> NSView {
            owner.makePreferenceRow(title: L10n.text(title), description: L10n.text(detail), control: control)
        }

        let direction = NSSegmentedControl(labels: TranslationDirection.allCases.map(\.title),
                                          trackingMode: .selectOne, target: nil, action: nil)
        direction.widthAnchor.constraint(equalToConstant: 180).isActive = true
        bind(direction, "direction", \.options.direction,
             read: { TranslationDirection.allCases[$0.selectedSegment] },
             show: { $0.selectedSegment = TranslationDirection.allCases.firstIndex(of: $1) ?? 0 })
        let translation = owner.makeSection(title: L10n.text("언어 및 번역"), rows: [
            row("번역 방향", "클립보드 번역창에서 바꾼 설정도 여기에 저장됩니다.", direction),
            row("영어 문장도 번역", "영어 중심 문장을 현재 목표 언어로 번역합니다.",
                toggle("english", \.options.includesEnglish)),
            row("원문 외 텍스트 보호", "원문 언어 이외의 텍스트와 숫자를 그대로 유지합니다.",
                toggle("protection", \.options.protectsNonSourceText)),
            row("번역 결과 표시", "완료된 번역부터 표시하거나 모든 번역이 끝난 뒤 한 번에 표시합니다.",
                popup("style", \.style, MirrorUpdateStyle.allCases, \.title)),
            row("번역 배경 불투명도", "자동으로 설정하면 이미지에는 96%, 텍스트에는 100%를 적용합니다.",
                opacityControl(owner))
        ])

        let fixed = row("지정 배율", "원본 크기는 100%입니다. 5%에서 1,600%까지 설정할 수 있습니다.",
                        integer(owner, "percent", \.window.percent, ClipboardWindowPreferences.percentRange, 5, "%"))
        updates.append { fixed.isHidden = $0.window.zoom != .fixed }
        let display = owner.makeSection(title: L10n.text("창 표시"), rows: [
            row("시작 배율", "다음 실행부터 적용합니다. 창에 맞추면 내용 전체가 보이도록 배율이 바뀝니다.",
                popup("zoom", \.window.zoom, ClipboardWindowPreferences.Zoom.allCases, \.title)),
            fixed,
            row("창 크기", "직접 조절한 창 크기를 유지할 수 있습니다. 처음에는 내용에 맞춰 열립니다.",
                popup("size", \.window.size, ClipboardWindowPreferences.Size.allCases, \.title))
        ])

        let language = row("인식 언어", "Vision OCR에 전달할 지원 언어 순서를 선택합니다.",
                           popup("language", \.ocr.language, OCRRecognitionLanguageChoice.allCases, \.title))
        let image = owner.makeSection(title: L10n.text("이미지 인식"), rows: [
            row("OCR 엔진", "복사한 이미지에만 사용합니다. 텍스트는 인식 과정 없이 바로 번역합니다.",
                popup("provider", \.ocr.provider, OCRProvider.allCases, \.title)),
            row("번역 글자 크기 보정", "선택한 OCR 엔진의 번역 글자 크기를 조절합니다. 100%는 보정 없음입니다.",
                integer(owner, "font", \.ocr.active.fontPercent, 50...150, 1, "%")),
            language
        ])
        let filter = owner.makeSection(title: L10n.text("인식 필터"), rows: [
            row("저신뢰도 라인 필터", "인식 신뢰도가 이 값보다 낮은 줄을 제외합니다. 원문 언어가 포함된 줄은 유지합니다.",
                decimal(owner, "confidence", \.ocr.active.confidence))
        ])
        let realtime = row("Realtime OCR", "Text OCR · Accurate · Current. 실시간 입력 배율과 언어 보정 설정입니다.",
                           pass(owner, "realtime", \.ocr.realtime))
        let refinement = row("Refinement OCR", "Text OCR · Accurate · Current. 보정 입력 배율과 언어 보정 설정입니다.",
                             pass(owner, "refinement", \.ocr.refinement))
        let vision = owner.makeSection(title: "Vision", rows: [
            row("OCR 실행 방식", "수동 실행에서 사용할 OCR 실행 흐름을 선택합니다.",
                popup("strategy", \.ocr.strategy, OCRExecutionStrategy.allCases, \.title)),
            realtime, refinement
        ])
        let threshold = row("보정 기준", "번역할 줄의 인식 신뢰도가 이 값보다 낮으면 보정 인식을 실행합니다.",
                            decimal(owner, "threshold", \.ocr.threshold))
        let conditions = owner.makeSection(title: L10n.text("Refinement 실행 조건"), rows: [
            row("항상 실행", "인식 신뢰도와 관계없이 보정 인식을 실행합니다.", toggle("alwaysRefine", \.ocr.alwaysRefine)),
            threshold,
            row("대기 시간", "첫 인식 결과를 처리한 뒤 보정 인식을 시작하기까지 기다리는 시간입니다.",
                integer(owner, "delay", \.ocr.delay, RefinementOCRPolicy.delayMillisecondsRange, 50, "ms"))
        ])
        updates.append { value in
            let usesVision = value.ocr.provider == .vision
            language.isHidden = !usesVision
            vision.isHidden = !usesVision
            realtime.isHidden = value.ocr.strategy == .refinementImmediately
            refinement.isHidden = value.ocr.strategy == .realtimeImmediately
            conditions.isHidden = !usesVision || value.ocr.strategy != .realtimeThenRefinement
            threshold.isHidden = value.ocr.alwaysRefine
        }
        advanced.orientation = .vertical
        advanced.alignment = .leading
        advanced.spacing = 16
        for section in [filter, vision, conditions] {
            advanced.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: advanced.widthAnchor).isActive = true
        }
        advanced.isHidden = true
        let disclosure = NSButton.settingsDisclosure(L10n.text("고급 OCR"), target: self, action: #selector(expand(_:)))
        disclosure.identifier = .init("clipboard.advanced")
        let group = NSStackView(views: [disclosure, advanced])
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 12
        advanced.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
        return [translation, display, image, group]
    }

    @objc private func expand(_ sender: NSButton) {
        advanced.isHidden = sender.state != .on
    }

    func refresh(_ preferences: Preferences? = nil) {
        let value = preferences ?? .load(from: defaults)
        updates.forEach { $0(value) }
        owner?.updateSectionSeparators()
    }

    // Commit only the edited field. The toolbar may have changed other values
    // while a text field was being edited.
    @objc private func commit(_ sender: NSControl) {
        guard let edit = edits[ObjectIdentifier(sender)] else { return }
        let old = Preferences.load(from: defaults)
        var value = old
        edit(&value)
        value.normalize()
        if old != value {
            value.save(to: defaults)
            onChange?(value)
        }
        refresh(value)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField { commit(field) }
    }

    private func bind<Control: NSControl, Value>(_ control: Control, _ id: String,
        _ key: WritableKeyPath<Preferences, Value>, read: @escaping (Control) -> Value,
        show: @escaping (Control, Value) -> Void) {
        control.identifier = .init("clipboard." + id)
        control.target = self
        control.action = #selector(commit(_:))
        if let field = control as? NSTextField { field.delegate = self }
        edits[ObjectIdentifier(control)] = { $0[keyPath: key] = read(control) }
        updates.append { value in
            if (control as? NSTextField)?.currentEditor() == nil { show(control, value[keyPath: key]) }
        }
    }

    private func toggle(_ id: String, _ key: WritableKeyPath<Preferences, Bool>) -> NSSwitch {
        let control = NSSwitch()
        bind(control, id, key, read: { $0.state == .on }, show: { $0.state = $1 ? .on : .off })
        return control
    }

    private func popup<Value: Equatable>(_ id: String, _ key: WritableKeyPath<Preferences, Value>,
                                         _ values: [Value], _ title: KeyPath<Value, String>) -> NSPopUpButton {
        let control = NSPopUpButton()
        control.addItems(withTitles: values.map { $0[keyPath: title] })
        bind(control, id, key, read: { values[$0.indexOfSelectedItem] },
             show: { $0.selectItem(at: values.firstIndex(of: $1) ?? 0) })
        return control
    }

    private func integer(_ owner: SettingsWindowController, _ id: String, _ key: WritableKeyPath<Preferences, Int>,
                         _ range: ClosedRange<Int>, _ increment: Double, _ unit: String) -> NSView {
        let field = NSTextField(), stepper = NSStepper()
        owner.configureNumberControl(field: field, stepper: stepper, range: range, increment: increment, action: #selector(commit(_:)))
        for control: NSControl in [field, stepper] {
            bind(control, control === field ? id : id + ".stepper", key,
                 read: { $0.integerValue }, show: { $0.integerValue = $1 })
        }
        return owner.makeNumberControl(field: field, stepper: stepper, unit: unit)
    }

    private func decimal(_ owner: SettingsWindowController, _ id: String,
                         _ key: WritableKeyPath<Preferences, Float>) -> NSView {
        let field = NSTextField(), stepper = NSStepper()
        owner.configureDecimalControl(field: field, stepper: stepper, range: 0...1, increment: 0.05, action: #selector(commit(_:)))
        for control: NSControl in [field, stepper] {
            bind(control, control === field ? id : id + ".stepper", key,
                 read: { $0.floatValue }, show: { $0.floatValue = $1 })
        }
        return owner.makeDecimalControl(field: field, stepper: stepper)
    }

    private func opacityControl(_ owner: SettingsWindowController) -> NSView {
        let field = NSTextField(), stepper = NSStepper()
        let auto = NSButton(checkboxWithTitle: L10n.text("자동"), target: nil, action: nil)
        owner.configureNumberControl(field: field, stepper: stepper, range: 0...100, increment: 1, action: #selector(commit(_:)))
        bind(field, "opacity", \.opacity, read: { $0.stringValue.isEmpty ? nil : CGFloat($0.integerValue) / 100 },
             show: { field, value in field.stringValue = value.map { String(Int(($0 * 100).rounded())) } ?? "" })
        bind(stepper, "opacity.stepper", \.opacity, read: { CGFloat($0.integerValue) / 100 },
             show: { $0.integerValue = Int((($1 ?? MirrorBackgroundOpacity.defaultValue) * 100).rounded()) })
        let number = owner.makeNumberControl(field: field, stepper: stepper, unit: "%")
        bind(auto, "opacity.auto", \.opacity, read: { $0.state == .on ? nil : MirrorBackgroundOpacity.defaultValue },
             show: { toggle, value in
                 toggle.state = value == nil ? .on : .off
                 number.isHidden = value == nil
             })
        return NSStackView(views: [number, auto])
    }

    private func pass(_ owner: SettingsWindowController, _ id: String,
                      _ key: WritableKeyPath<Preferences, ClipboardOCRPreferences.VisionPass>) -> NSView {
        func field(_ name: String, _ parameter: WritableKeyPath<ClipboardOCRPreferences.VisionPass, Float>,
                   _ range: ClosedRange<Float>, _ digits: Int) -> NSTextField {
            let field = NSTextField()
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.minimum = NSNumber(value: range.lowerBound)
            formatter.maximum = NSNumber(value: range.upperBound)
            formatter.maximumFractionDigits = digits
            field.formatter = formatter
            field.alignment = .right
            field.widthAnchor.constraint(equalToConstant: 64).isActive = true
            bind(field, id + "." + name, key.appending(path: parameter),
                 read: { $0.floatValue }, show: { $0.floatValue = $1 })
            return field
        }
        let height = field("height", \.minimumTextHeight, OCRSettings.minimumTextHeightRange, 3)
        let scale = field("scale", \.imageScale, OCRSettings.imageScaleRange, 1)
        scale.toolTip = L10n.text("OCR 입력 이미지 확대 배율 (1.0–3.0배)")
        let stack = owner.makeOCRControl(height: height, scale: scale,
            correction: toggle(id + ".correction", key.appending(path: \.usesLanguageCorrection)),
            autoLanguage: toggle(id + ".autoLanguage", key.appending(path: \.automaticallyDetectsLanguage)))
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 0, bottom: 12, right: 0)
        return stack
    }
}
