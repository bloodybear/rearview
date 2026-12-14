import AppKit

/// Edits all schedules without changing the active recognition mode.
@MainActor final class RefreshSettingsPane: NSObject, NSTextFieldDelegate {
    private let presets = [RefreshPreset.efficient, .balanced, .responsive]
    private let selector = NSSegmentedControl()
    private let custom = NSButton()
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let sensitivity = NSPopUpButton()
    private var advanced: [NSView] = []
    private struct Number {
        let field: NSTextField
        let stepper: NSStepper
        let range: ClosedRange<Int>
        let fallback: Int
        let dependency: String?
    }
    private var numbers: [String: Number] = [:]
    private var switches: [String: (control: NSSwitch, dependency: String?)] = [:]
    private weak var owner: SettingsWindowController?

    func sections(in owner: SettingsWindowController) -> [NSView] {
        self.owner = owner
        selector.segmentCount = presets.count
        selector.trackingMode = .selectOne
        selector.segmentDistribution = .fillEqually
        selector.controlSize = .large
        selector.target = self
        selector.action = #selector(selectPreset)
        selector.identifier = .init("performance.presets")
        selector.setAccessibilityLabel(L10n.text("갱신 성능"))
        for (index, preset) in presets.enumerated() {
            selector.setLabel(preset.title, forSegment: index)
            selector.setImage(NSImage(systemSymbolName: ["leaf","scale.3d","bolt"][index], accessibilityDescription: nil), forSegment: index)
        }
        custom.title = L10n.text("사용자 지정 복원")
        custom.bezelStyle = .rounded
        custom.target = self
        custom.action = #selector(restoreCustom)
        summary.font = .systemFont(ofSize: 12)
        summary.textColor = .secondaryLabelColor
        let status = NSStackView(views: [summary, custom])
        status.alignment = .centerY
        custom.setContentCompressionResistancePriority(.required, for: .horizontal)
        let description = note("캡처 속도와 AX, Vision, Yomi, 하이브리드의 갱신 간격을 함께 바꿉니다.")
        let top = NSStackView(views: [description, selector, status])
        top.orientation = .vertical
        top.alignment = .leading
        top.spacing = 12
        top.edgeInsets = NSEdgeInsets(top: 14, left: 0, bottom: 14, right: 0)
        for view in [description,selector,status] { view.widthAnchor.constraint(equalTo: top.widthAnchor).isActive = true }
        let performance = owner.makeSection(title: L10n.text("갱신 성능"), rows: [top])
        sensitivity.addItems(withTitles: ChangeSensitivity.allCases.map(\.title))
        sensitivity.target = self
        sensitivity.action = #selector(sensitivityChanged(_:))
        let detection = owner.makeSection(title: L10n.text("화면 변화"), rows: [
            owner.makePreferenceRow(title: L10n.text("변화 감지 민감도"),
                description: L10n.text("화면 공유 중 너무 자주 갱신되면 낮추고, 작은 글자 변화를 놓치면 높이세요. 성능 설정과 독립적으로 적용됩니다."), control: sensitivity)
        ])
        let disclosure = NSButton.settingsDisclosure(L10n.text("고급 갱신 설정"), target: self, action: #selector(toggle(_:)))
        disclosure.identifier = .init("performance.advanced")
        let reset = NSButton(title: L10n.text("성능 기본값 복원"), target: self, action: #selector(resetTiming))
        reset.toolTip = L10n.text("갱신 간격, 민감도와 갱신 최적화를 초기화합니다. 마지막 사용자 지정 간격은 보관합니다.")
        let toolbar = NSStackView(views: [disclosure, NSView(), reset])
        func row(_ title: String, _ help: String, _ key: String, _ fallback: Int, _ range: ClosedRange<Int> = 0...2000) -> NSView {
            let unit = NSTextField(labelWithString: key == CapturePolicy.targetFPSKey ? "fps" : "ms")
            unit.textColor = .secondaryLabelColor
            let control = NSStackView(views: [number(key, fallback, range, L10n.text(title)), unit])
            return owner.makePreferenceRow(title: L10n.text(title), description: L10n.text(help), control: control)
        }
        let intervals = owner.makeSection(title: L10n.text("최소 갱신 간격"), rows: [
            row("화면 캡처 속도", "초당 화면을 확인하는 횟수입니다. 실제 번역 속도는 문서와 인식 방식에 따라 달라집니다.", CapturePolicy.targetFPSKey, AppDefaults.captureTargetFPS, CapturePolicy.targetFPSRange),
            table(),
            note("간격은 작업을 다시 시작하기까지의 최소 시간입니다. 부분 갱신을 끄면 스크롤 재사용도 중지됩니다.", padded: true)
        ])
        let settle = owner.makeSection(title: L10n.text("화면이 멈춘 뒤"), rows: [
            row("AX 안정 갱신 대기", "화면 변화가 멈춘 뒤 최종 갱신까지 기다리는 시간입니다.", CapturePolicy.axSettleMillisecondsKey, CapturePolicy.defaultAXSettleMilliseconds),
            row("Vision 보정 대기", "Vision 단독 모드에서 보정 인식을 시작하기 전 대기 시간입니다.", RefinementOCRPolicy.delayMillisecondsKey, RefinementOCRPolicy.defaultDelayMilliseconds, RefinementOCRPolicy.delayMillisecondsRange)
        ])
        let hybrid = owner.makeSection(title: L10n.text("하이브리드 세부 설정"), rows: [
            row("선행 인식 최소 간격", "Yomi 선행 인식은 위 표의 간격과 이 값 중 더 긴 시간을 적용합니다.", HybridTiming.floorKey, HybridTiming.balanced.previewFloor, 100...2000),
            row("작은 변화 확인 대기", "연속 편집이나 작은 스크롤 뒤 Vision 확인을 기다리는 시간입니다.", HybridTiming.localKey, HybridTiming.balanced.localDelay),
            row("큰 변화 확인 대기", "화면이 계속 크게 바뀔 때 Vision 확인을 기다리는 시간입니다.", HybridTiming.motionKey, HybridTiming.balanced.motionDelay)
        ])
        advanced = [intervals, settle, hybrid]
        advanced.forEach { $0.isHidden = true }
        return [performance, detection, toolbar] + advanced
    }

    private func note(_ text: String, padded: Bool = false) -> NSView {
        let label = NSTextField(wrappingLabelWithString: L10n.text(text))
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        if !padded { return label }
        let stack = NSStackView(views: [label])
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 0, bottom: 12, right: 0)
        return stack
    }

    private func table() -> NSView {
        let full = L10n.text("전체 (ms)")
        let partial = L10n.text("부분 (ms)")
        let reuse = L10n.text("스크롤 재사용")
        let enable = L10n.text("부분 갱신")
        let headers = [L10n.text("인식 방식"), full, partial, enable, reuse]
        var rows: [[NSView]] = [headers.map { title in
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.textColor = .secondaryLabelColor
            return label
        }]
        func add(_ name: String, _ fullKey: String, _ partKey: String, _ enabled: String, _ scroll: String,
                 _ defaultFull: Int, _ defaultPart: Int, preview: Bool = false) {
            let label = NSTextField(labelWithString: name)
            let cells = [number(fullKey, defaultFull, 100...2000, name + " " + full),
                         number(partKey, defaultPart, 0...2000, name + " " + partial, dependency: enabled)]
            let toggles: [NSView] = preview ? [NSView(), NSView()] : [
                toggleControl(enabled, name + " " + enable), toggleControl(scroll, name + " " + reuse, dependency: enabled)]
            rows.append([label] + cells + toggles)
        }
        add("AX", CapturePolicy.axRefreshIntervalMillisecondsKey, AXPartialPreference.intervalKey,
            AXPartialPreference.key, AXScrollPreference.key, AppDefaults.axRefreshIntervalMilliseconds, AXPartialPreference.defaultIntervalMilliseconds)
        for profile in [OCRProfile(.vision), OCRProfile(.yomi), .confirmation, .preview] {
            let name = profile.choice != .hybrid ? profile.choice.title :
                L10n.text(profile.provider == .vision ? "하이브리드 · 확인" : "하이브리드 · 선행")
            let vision = profile.provider == .vision
            add(name, profile.fullKey, profile.partialKey, profile.partialEnabledKey, profile.scrollEnabledKey,
                vision ? AppDefaults.realtimeOCRIntervalMilliseconds : OCRProviderSettings.defaultYomiIntervalMilliseconds,
                vision ? OCRProviderSettings.defaultVisionPartialIntervalMilliseconds : OCRProviderSettings.defaultPartialIntervalMilliseconds,
                preview: profile == .preview)
        }
        let grid = NSGridView(views: rows)
        grid.columnSpacing = 12
        grid.rowSpacing = 12
        grid.xPlacement = .center
        grid.yPlacement = .center
        grid.column(at: 0).xPlacement = .leading
        for index in [3,4] { grid.mergeCells(inHorizontalRange: NSRange(location: index, length: 1), verticalRange: NSRange(location: 4, length: 2)) }
        let wrapper = NSStackView(views: [grid])
        wrapper.edgeInsets = NSEdgeInsets(top: 14, left: 0, bottom: 14, right: 0)
        return wrapper
    }

    private func number(_ key: String, _ fallback: Int, _ range: ClosedRange<Int>, _ label: String,
                        dependency: String? = nil) -> NSView {
        let field = NSTextField()
        field.alignment = .right
        field.delegate = self
        field.widthAnchor.constraint(equalToConstant: 52).isActive = true
        let formatter = NumberFormatter()
        formatter.allowsFloats = false
        formatter.minimum = NSNumber(value: range.lowerBound)
        formatter.maximum = NSNumber(value: range.upperBound)
        field.formatter = formatter
        let stepper = NSStepper()
        stepper.minValue = Double(range.lowerBound)
        stepper.maxValue = Double(range.upperBound)
        stepper.increment = key == CapturePolicy.targetFPSKey ? 1 : 10
        for control in [field as NSControl, stepper] {
            control.identifier = .init(key)
            control.setAccessibilityLabel(label)
            control.target = self
            control.action = #selector(editNumber(_:))
            control.toolTip = "\(range.lowerBound)–\(range.upperBound)"
        }
        numbers[key] = Number(field: field, stepper: stepper, range: range, fallback: fallback, dependency: dependency)
        return NSStackView(views: [field, stepper])
    }

    private func toggleControl(_ key: String, _ label: String, dependency: String? = nil) -> NSSwitch {
        let control = NSSwitch()
        control.identifier = .init(key)
        control.setAccessibilityLabel(label)
        control.action = #selector(editToggle(_:))
        control.target = self
        switches[key] = (control, dependency)
        return control
    }

    func refresh() {
        let timing = RefreshTiming.load()
        let preset = timing.preset
        selector.selectedSegment = presets.firstIndex(of: preset) ?? -1
        custom.isHidden = preset == .custom || RefreshTiming.savedCustom() == nil
        switch preset {
        case .efficient: summary.stringValue = L10n.text("화면 공유나 영상에서 CPU 사용량을 줄입니다.")
        case .balanced: summary.stringValue = L10n.text("일반 문서에 권장합니다. 반응 속도와 CPU 사용량의 균형을 맞춥니다.")
        case .responsive: summary.stringValue = L10n.text("스크롤과 편집을 빠르게 따라갑니다. CPU 사용량이 늘 수 있습니다.")
        case .custom: summary.stringValue = L10n.text("사용자 지정 간격을 사용 중입니다.")
        }
        sensitivity.selectItem(withTitle: ChangeSensitivity.load().title)
        let defaults = UserDefaults.standard
        func enabled(_ key: String?) -> Bool {
            guard let key, defaults.object(forKey: key) != nil else { return true }
            return defaults.bool(forKey: key)
        }
        for (key, item) in switches {
            item.control.state = enabled(key) ? .on : .off
            item.control.isEnabled = enabled(item.dependency)
        }
        for (key, item) in numbers {
            let value = defaults.object(forKey: key) == nil ? item.fallback : defaults.integer(forKey: key)
            let valid = min(item.range.upperBound, max(value, item.range.lowerBound))
            item.field.integerValue = valid
            item.stepper.integerValue = valid
            item.stepper.isEnabled = enabled(item.dependency)
            item.field.isEnabled = item.stepper.isEnabled
        }
    }

    private func publish() {
        refresh()
        owner?.onCapturePolicyChange?(CapturePolicy.load())
    }

    @objc private func toggle(_ sender: NSButton) {
        advanced.forEach { $0.isHidden = sender.state != .on }
    }

    @objc private func selectPreset() {
        guard presets.indices.contains(selector.selectedSegment) else { return }
        presets[selector.selectedSegment].apply()
        publish()
    }

    @objc private func resetTiming() {
        RefreshPreset.balanced.apply()
        for key in Array(switches.keys) + [ChangeSensitivity.key] { UserDefaults.standard.removeObject(forKey: key) }
        publish()
    }

    @objc private func restoreCustom() {
        RefreshPreset.custom.apply()
        publish()
    }

    @objc private func editToggle(_ sender: NSSwitch) {
        guard let key = sender.identifier?.rawValue, switches[key] != nil else { return }
        UserDefaults.standard.set(sender.state == .on, forKey: key)
        publish()
    }

    @objc private func sensitivityChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard ChangeSensitivity.allCases.indices.contains(index) else { return }
        UserDefaults.standard.set(ChangeSensitivity.allCases[index].rawValue, forKey: ChangeSensitivity.key)
        publish()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField { editNumber(field) }
    }

    @objc private func editNumber(_ sender: NSControl) {
        guard let key = sender.identifier?.rawValue, let item = numbers[key] else { return }
        let value = min(item.range.upperBound, max(sender.integerValue, item.range.lowerBound))
        let defaults = UserDefaults.standard
        if (defaults.object(forKey: key) as? NSNumber)?.intValue == value { return }
        defaults.set(value, forKey: key)
        publish()
    }
}
