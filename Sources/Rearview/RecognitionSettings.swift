import AppKit

extension SettingsWindowController {
    func recognitionSections() -> [NSView] {
        let languageAndTranslationSection = makeSection(title: L10n.text("언어 및 번역"), rows: [
            makePreferenceRow(
                title: L10n.text("번역 방향"),
                description: L10n.text("화면에서 번역할 소스 언어와 결과 언어를 선택합니다."),
                control: translationDirectionControl
            ),
            makePreferenceRow(
                title: L10n.text("영어 문장도 번역"),
                description: L10n.text("영어 중심 문장을 현재 목표 언어로 번역합니다. 원문 외 텍스트 보호가 켜져 있어도 적용하며, 코드 블록의 보호 정책은 유지합니다."),
                control: translateEnglish
            ),
            makePreferenceRow(
                title: L10n.text("원문 외 텍스트 보호"),
                description: L10n.text("영어와 숫자 등 원문 언어 밖의 내용을 그대로 유지합니다. 문맥이 나뉘어 번역될 수 있습니다."),
                control: protectNonSourceText,
                verticalInset: SettingsLayoutMetrics.compoundRowVerticalInset
            ),
        ])
        extractionPopup.removeAllItems()
        extractionPopup.addItems(withTitles: ["AX", "OCR"])
        extractionPopup.selectItem(at: TextExtractionPreference.load() == .ax ? 0 : 1)
        extractionPopup.target = self
        extractionPopup.action = #selector(changeExtractionMode)
        let extractionSection = makeSection(title: L10n.text("추출 방식"), rows: [
            makePreferenceRow(title: L10n.text("AX/OCR 모드"), description: L10n.text("AX는 Notion 단일 앱에서 지원합니다. 다른 앱 또는 모든 앱 대상에서는 OCR을 사용합니다."), control: extractionPopup),
            makePreferenceRow(title: L10n.text("AX 좌표 보정"), description: L10n.text("현재 화면의 텍스트 위치를 확인하여 AX 본문 좌표를 보정합니다."), control: axCoordinateCorrectionSwitch),
        ])
        ocrProviderPopup.removeAllItems()
        ocrProviderPopup.addItems(withTitles: OCRProviderChoice.allCases.map(\.title))
        ocrProviderPopup.target = self
        ocrProviderPopup.action = #selector(ocrProviderChanged(_:))
        let automaticRow = makePreferenceRow(title: L10n.text("자동 모드"), description: L10n.text("자동 갱신에서 사용할 OCR 실행 흐름을 선택합니다."), control: automaticStrategyPopup)
        let manualRow = makePreferenceRow(title: L10n.text("수동 모드"), description: L10n.text("수동 실행에서 사용할 OCR 실행 흐름을 선택합니다."), control: manualStrategyPopup)
        let info = NSTextField(wrappingLabelWithString: "")
        engineInfo = info
        configureNumberControl(field: fontCorrectionField, stepper: fontCorrectionStepper,
            range: 50...150, increment: 1, action: #selector(fontCorrectionChanged(_:)))
        let fontCorrectionRow = makePreferenceRow(title: L10n.text("번역 글자 크기 보정"), description: L10n.text("선택한 OCR 엔진의 번역 글자 크기를 조절합니다. 100%는 보정 없음입니다."), control: makeNumberControl(field: fontCorrectionField, stepper: fontCorrectionStepper, unit: "%"))
        let languageRow = makePreferenceRow(title: L10n.text("인식 언어"), description: L10n.text("Vision OCR에 전달할 지원 언어 순서를 선택합니다."), control: recognitionLanguagesPopup)
        let ocrExecutionSection = makeSection(title: L10n.text("OCR 실행 방식"), rows: [
            makePreferenceRow(title: L10n.text("OCR 엔진"), description: "", control: ocrProviderPopup, detail: info),
            fontCorrectionRow,
            languageRow,
        ])
        configureNumberControl(field: previewFont, stepper: previewFontStepper, range: 50...150, increment: 1, action: #selector(previewChanged(_:)))
        configureDecimalControl(field: previewConfidence, stepper: previewConfidenceStepper,
            range: OCRRecognitionPolicy.minimumConfidenceRange, increment: 0.05, action: #selector(previewChanged(_:)))
        let preview = makeSection(title: L10n.text("하이브리드 · 선행"), rows: [
            makePreferenceRow(title: L10n.text("번역 글자 크기 보정"), description: L10n.text("Yomi로 먼저 표시하는 번역에 적용됩니다."), control: makeNumberControl(field: previewFont, stepper: previewFontStepper, unit: "%")),
            makePreferenceRow(title: L10n.text("저신뢰도 라인 필터"), description: L10n.text("선행 인식에서 신뢰도가 낮은 줄을 제외합니다."), control: makeDecimalControl(field: previewConfidence, stepper: previewConfidenceStepper))
        ])
        previewSection = preview
        let languageSection = makeSection(title: L10n.text("인식 필터"), rows: [
            makePreferenceRow(title: L10n.text("저신뢰도 라인 필터"), description: L10n.text("일본어가 포함되지 않은 OCR 라인을 버릴 최소 confidence입니다. 0.00–1.00 범위이며 일본어 라인은 보호됩니다."), control: makeDecimalControl(field: ocrFilterConfidenceField, stepper: ocrFilterConfidenceStepper)),
        ])
        let strategy = makeSection(title: "Vision", rows: [automaticRow, manualRow])
        let refinementConditionSection = makeSection(title: L10n.text("Refinement 실행 조건"), rows: [
            makePreferenceRow(title: L10n.text("항상 실행"), description: L10n.text("일본어 줄의 신뢰도와 관계없이 보정 OCR을 실행합니다."), control: refinementAlwaysRunSwitch),
            makePreferenceRow(title: L10n.text("일본어 줄 신뢰도 <"), description: L10n.text("일본어 줄이 이 값보다 낮은 경우 보정 OCR을 실행합니다."), control: refinementConfidenceField),
        ])
        let rows = makeAdvancedOCRRows()
        let advancedProfile = makeSection(title: "Vision OCR", rows: rows)
        strategyRows = [strategy, refinementConditionSection, rows[1]]
        visionOnlyRows = [advancedProfile, languageRow]
        let parts = [languageSection, preview, strategy, refinementConditionSection, advancedProfile]
        let body = NSStackView(views: parts)
        body.spacing = 16
        for part in parts { part.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        body.orientation = .vertical
        body.alignment = .leading
        body.isHidden = true
        advancedOCRBody = body
        let disclosure = NSButton.settingsDisclosure(L10n.text("고급 OCR"), target: self, action: #selector(toggleAdvancedOCR(_:)))
        let advancedOCRSection = NSStackView(views: [disclosure, body])
        advancedOCRSection.orientation = .vertical
        advancedOCRSection.alignment = .leading
        body.widthAnchor.constraint(equalTo: advancedOCRSection.widthAnchor).isActive = true
        return [languageAndTranslationSection, extractionSection, ocrExecutionSection, advancedOCRSection]
    }

    @objc func previewChanged(_ sender: NSControl) {
        if sender === previewFontStepper || sender === previewFont {
            let value = min(150, max(50, sender.integerValue))
            UserDefaults.standard.set(value, forKey: OCRProfile.preview.fontKey)
            onFontCorrectionChange?()
        } else {
            UserDefaults.standard.set(OCRRecognitionPolicy.clamp(Float(sender.doubleValue)), forKey: OCRProfile.preview.confidenceKey)
            onOCRProviderChange?(.load())
        }
        updateOCRProviderControls()
    }

    @objc func refinementOCRPolicyChanged(_ sender: Any?) {
        let automaticIndex = automaticStrategyPopup.indexOfSelectedItem
        let manualIndex = manualStrategyPopup.indexOfSelectedItem
        let policy = RefinementOCRPolicy(
            automaticStrategy: OCRExecutionStrategy.allCases.indices.contains(automaticIndex)
                ? OCRExecutionStrategy.allCases[automaticIndex]
                : RefinementOCRPolicy.defaultAutomaticStrategy,
            manualStrategy: OCRExecutionStrategy.allCases.indices.contains(manualIndex)
                ? OCRExecutionStrategy.allCases[manualIndex]
                : RefinementOCRPolicy.defaultManualStrategy,
            alwaysRun: refinementAlwaysRunSwitch.state == .on,
            confidenceThreshold: Float(refinementConfidenceField.stringValue) ?? RefinementOCRPolicy.defaultConfidenceThreshold,
            delayMilliseconds: RefinementOCRPolicy.load().delayMilliseconds)
        refinementConfidenceField.stringValue = String(format: "%.2f", policy.confidenceThreshold)
        policy.save()
        onRefinementOCRPolicyChange?(policy)
    }

    @objc func toggleAdvancedOCR(_ sender: NSButton) {
        advancedOCRBody?.isHidden = sender.state != .on
    }

    @objc func fontCorrectionChanged(_ sender: Any?) {
        if sender as AnyObject === fontCorrectionStepper { fontCorrectionField.integerValue = fontCorrectionStepper.integerValue }
        UserDefaults.standard.set(min(150, max(50, fontCorrectionField.integerValue)), forKey: OCRProfile.active().fontKey)
        updateOCRProviderControls()
        onFontCorrectionChange?()
    }

    func updateSectionSeparators() {
        for item in conditionalSeparators {
            item.separator.isHidden = item.row.isHidden || !item.preceding.contains { !$0.isHidden }
        }
    }

    func updateOCRProviderControls() {
        fontCorrectionField.integerValue = OCRProfile.active().font()
        fontCorrectionStepper.integerValue = fontCorrectionField.integerValue
        let choice = OCRProviderChoice.load()
        let vision = choice.provider == .vision
        let hasStrategies = choice == .vision
        strategyRows.forEach { $0.isHidden = !hasStrategies }
        previewSection?.isHidden = choice != .hybrid
        previewFont.integerValue = OCRProfile.preview.font()
        previewFontStepper.integerValue = previewFont.integerValue
        previewConfidence.stringValue = String(format: "%.2f", OCRProfile.preview.confidence())
        previewConfidenceStepper.doubleValue = Double(OCRProfile.preview.confidence())
        visionOnlyRows.forEach { $0.isHidden = !vision }
        updateSectionSeparators()
        switch choice {
        case .hybrid: engineInfo?.stringValue = L10n.text("Yomi로 먼저 인식하고 Vision으로 확인합니다. 아래 글자 크기와 언어는 확인 및 수동 갱신용입니다. 선행 인식은 고급 OCR에서 조정하세요.")
        case .vision, .yomi:
            engineInfo?.stringValue = L10n.text("모드마다 설정을 따로 저장합니다. 갱신 간격은 갱신 및 성능에서 조절하세요.")
        }
        recognitionLanguagesPopup.isEnabled = vision
        [automaticStrategyPopup, manualStrategyPopup, refinementAlwaysRunSwitch, refinementConfidenceField].forEach { $0.isEnabled = hasStrategies }
        for mode in [OCRMode.realtime, .refinement] {
            ocrHeightFields[mode]?.isEnabled = vision
            ocrScaleFields[mode]?.isEnabled = vision
            ocrCorrectionSwitches[mode]?.isEnabled = vision
            ocrAutoLanguageSwitches[mode]?.isEnabled = vision
        }
    }

    @objc func ocrProviderChanged(_ sender: Any?) {
        let index = ocrProviderPopup.indexOfSelectedItem
        guard OCRProviderChoice.allCases.indices.contains(index) else { return }
        let choice = OCRProviderChoice.allCases[index]
        window?.makeFirstResponder(nil)
        choice.save()
        refresh()
        onOCRProviderChange?(choice)
    }

    @objc func ocrDebugSettingChanged(_ sender: Any?) {
        for mode in [OCRMode.realtime, .refinement] {
            guard let sender = sender as? NSControl,
                  sender === ocrHeightFields[mode] || sender === ocrScaleFields[mode] ||
                  sender === ocrCorrectionSwitches[mode] || sender === ocrAutoLanguageSwitches[mode],
                  mode != .refinement || OCRProviderChoice.load() == .vision else { continue }
            let previousSettings = OCRSettings.load(mode: mode)
            let height = Float(ocrHeightFields[mode]!.stringValue) ?? previousSettings.minimumTextHeight
            let scale = Float(ocrScaleFields[mode]!.stringValue) ?? previousSettings.imageScale
            let finalSettings = OCRSettings(
                minimumTextHeight: height,
                usesLanguageCorrection: ocrCorrectionSwitches[mode]!.state == .on,
                automaticallyDetectsLanguage: ocrAutoLanguageSwitches[mode]!.state == .on, imageScale: scale)
            finalSettings.save(mode: mode)
            ocrHeightFields[mode]?.stringValue = String(format: "%.3f", finalSettings.minimumTextHeight)
            ocrScaleFields[mode]?.stringValue = String(format: "%.1f", finalSettings.imageScale)
            onOCRSettingsChange?(mode, finalSettings)
        }
    }

    @objc func ocrFilterConfidenceChanged(_ sender: Any?) {
        if sender as AnyObject === ocrFilterConfidenceStepper {
            ocrFilterConfidenceField.doubleValue = ocrFilterConfidenceStepper.doubleValue
        }
        let confidence = OCRRecognitionPolicy.clamp(Float(ocrFilterConfidenceField.doubleValue))
        ocrFilterConfidenceField.stringValue = String(format: "%.2f", confidence)
        ocrFilterConfidenceStepper.doubleValue = Double(confidence)
        OCRRecognitionPolicy.save(confidence)
        onOCRProviderChange?(.load())
    }

    @objc func recognitionLanguagesChanged() {
        guard OCRRecognitionLanguageChoice.allCases.indices.contains(
            recognitionLanguagesPopup.indexOfSelectedItem
        ) else { return }
        let choice = OCRRecognitionLanguageChoice.allCases[
            recognitionLanguagesPopup.indexOfSelectedItem
        ]
        choice.save()
        onOCRProviderChange?(.load())
    }
}
