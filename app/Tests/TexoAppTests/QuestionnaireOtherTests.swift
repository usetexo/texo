import AppKit
import Foundation
import Testing
import TexoCore
@testable import TexoApp

@Suite(.serialized) @MainActor
struct QuestionnaireOtherTests {
    private func feed(_ model: AgentStreamModel, _ event: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: event)
        model.ingestForProbe(String(decoding: data, as: UTF8.self))
    }

    private func allTextFields(in view: NSView) -> [NSTextField] {
        var result: [NSTextField] = []
        if let tf = view as? NSTextField, tf.isEditable {
            result.append(tf)
        }
        for sub in view.subviews {
            result.append(contentsOf: allTextFields(in: sub))
        }
        return result
    }

    private func allButtons(in view: NSView) -> [NativeCustomButton] {
        var result: [NativeCustomButton] = []
        if let btn = view as? NativeCustomButton {
            result.append(btn)
        }
        for sub in view.subviews {
            result.append(contentsOf: allButtons(in: sub))
        }
        return result
    }

    private func optionCards(in card: NativeUserInputCardView) -> [NativeSurfaceView] {
        card.subviews.compactMap { sub in
            guard let surface = sub as? NativeSurfaceView else { return nil }
            return surface.subviews.contains { $0 is NativeCustomButton } ? surface : nil
        }
    }

    @Test func userInputRequiredDecodesAllowOtherRequiredFallbacksAndLegacyCodable() throws {
        let model = AgentStreamModel(probeSessionID: "decode-other")
        defer { model.detach() }

        try feed(model, [
            "seq": 1,
            "type": "user_input_required",
            "request_id": "req-1",
            "questions": [
                [
                    "id": "q1",
                    "header": "问题",
                    "question": "Pick one",
                    "options": [["label": "A", "description": ""], ["label": "B", "description": ""]],
                    "multi_select": false,
                    "allow_other": false,
                    "required": false
                ],
                [
                    "id": "q2",
                    "header": "问题",
                    "question": "Legacy enum",
                    "options": [["label": "X", "description": ""]],
                    "multi_select": false,
                    "other_field": NSNull()
                ],
                [
                    "id": "q3",
                    "header": "问题",
                    "question": "With other",
                    "options": [["label": "Y", "description": ""]],
                    "multi_select": true,
                    "allow_other": true
                ]
            ]
        ])

        let first = try #require(model.pendingUserInput)
        #expect(first.questions.count == 3)
        #expect(first.questions[0].allowOther == false)
        #expect(first.questions[0].required == false)
        #expect(first.questions[1].allowOther == false)
        #expect(first.questions[1].required == true)
        #expect(first.questions[2].allowOther == true)
        #expect(first.questions[2].multiSelect == true)

        try feed(model, [
            "seq": 2,
            "type": "user_input_required",
            "request_id": "req-url",
            "mode": "url",
            "questions": [[
                "id": "url_confirm",
                "header": "github",
                "question": "Authorize",
                "options": [["label": "Continue / Confirm", "description": ""], ["label": "Cancel", "description": ""]],
                "multi_select": false
            ]]
        ])
        let urlInput = try #require(model.pendingUserInput)
        #expect(urlInput.questions[0].allowOther == false)

        let legacyData = Data(#"{"id":"q","header":"H","question":"Q","options":[],"multiSelect":false}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(AgentStreamUserInput.Question.self, from: legacyData)
        #expect(legacyDecoded.allowOther == true)
        #expect(legacyDecoded.required == true)
    }

    @Test func questionnaireViewModelHandlesOptionalAllowOtherMultiAndSingle() {
        let vm = AgentQuestionnaireViewModel()
        let requiredQ = AgentStreamUserInput.Question(
            id: "q1", header: "必答", question: "Required",
            options: [.init(label: "A", description: ""), .init(label: "B", description: "")],
            multiSelect: false, allowOther: true, required: true
        )
        let optionalQ = AgentStreamUserInput.Question(
            id: "q2", header: "选填", question: "Optional",
            options: [.init(label: "C", description: "")],
            multiSelect: false, allowOther: false, required: false
        )
        let input = AgentStreamUserInput(id: "i1", callID: "", questions: [requiredQ, optionalQ])

        #expect(!vm.complete(input))
        vm.custom["q2"] = "should be ignored"
        #expect(vm.answer(for: optionalQ) == nil)
        #expect(!vm.complete(input))

        vm.toggle("A", in: requiredQ)
        #expect(vm.complete(input))
        #expect(vm.answers(input) == ["q1": "A"])

        let allOptional = AgentStreamUserInput(
            id: "i2", callID: "",
            questions: [
                AgentStreamUserInput.Question(
                    id: "opt1", header: "选填", question: "Opt1",
                    options: [.init(label: "1", description: "")],
                    multiSelect: false, allowOther: true, required: false
                ),
                optionalQ
            ]
        )
        let vmOptional = AgentQuestionnaireViewModel()
        #expect(!vmOptional.complete(allOptional))
        vmOptional.toggle("1", in: allOptional.questions[0])
        #expect(vmOptional.complete(allOptional))
        #expect(vmOptional.answers(allOptional) == ["opt1": "1"])

        let multiQ = AgentStreamUserInput.Question(
            id: "qm", header: "多选", question: "Multi",
            options: [.init(label: "Alpha", description: ""), .init(label: "Beta", description: "")],
            multiSelect: true, allowOther: true, required: true
        )
        let vmMulti = AgentQuestionnaireViewModel()
        vmMulti.toggle("Alpha", in: multiQ)
        vmMulti.custom["qm"] = "Extra"
        #expect(vmMulti.answer(for: multiQ) == "Alpha, Extra")

        let vmSingle = AgentQuestionnaireViewModel()
        vmSingle.custom["q1"] = "typed first"
        vmSingle.toggle("B", in: requiredQ)
        #expect(vmSingle.custom["q1"] == "")
        #expect(vmSingle.answer(for: requiredQ) == "B")
    }

    @Test func nativeCardHidesOrLabelsInputsAndSyncsSingleSelectState() {
        let strictQ = AgentStreamUserInput.Question(
            id: "strict", header: "单选", question: "Strict choice",
            options: [.init(label: "One", description: ""), .init(label: "Two", description: "")],
            multiSelect: false, allowOther: false, required: true
        )
        let freeReq = AgentStreamUserInput.Question(
            id: "freeReq", header: "文本", question: "Free required",
            options: [], multiSelect: false, allowOther: false, required: true
        )
        let freeOpt = AgentStreamUserInput.Question(
            id: "freeOpt", header: "文本", question: "Free optional",
            options: [], multiSelect: false, allowOther: true, required: false
        )
        let withOther = AgentStreamUserInput.Question(
            id: "withOther", header: "选项", question: "With other",
            options: [.init(label: "X", description: ""), .init(label: "Y", description: "")],
            multiSelect: false, allowOther: true, required: false
        )
        let input = AgentStreamUserInput(
            id: "card-1", callID: "",
            questions: [strictQ, freeReq, freeOpt, withOther]
        )

        var submitted: [[String: String]] = []
        let card = NativeUserInputCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 600))
        let h = card.configure(
            input: input, agentLabel: "Antigravity", style: .current, navigating: false, width: 420
        ) { response in
            if case .answers(let answers) = response {
                submitted.append(answers)
            }
        }
        card.frame = NSRect(x: 0, y: 0, width: 420, height: h)

        let window = ProbeSupport.OffscreenWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 500, height: 800),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        defer { window.orderOut(nil) }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 800))
        host.addSubview(card)
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()

        let fields = allTextFields(in: card)
        #expect(fields.count == 3)
        #expect(fields.first { $0.identifier?.rawValue == "strict" } == nil)
        #expect(fields.first { $0.identifier?.rawValue == "freeReq" }?.placeholderString == L10n.tr("Type an answer…"))
        #expect(fields.first { $0.identifier?.rawValue == "freeOpt" }?.placeholderString == L10n.tr("Type an answer (optional)…"))
        #expect(fields.first { $0.identifier?.rawValue == "withOther" }?.placeholderString == L10n.tr("Other…"))

        let buttons = allButtons(in: card)
        let optionButtons = buttons.filter { $0.titleText.isEmpty }
        // strict (2) + withOther (2) = 4 option hit buttons
        #expect(optionButtons.count == 4)

        let submitBefore = buttons.first { $0.titleText == L10n.tr("Answer") }
        #expect(submitBefore?.isEnabled == false)

        // Answer required questions (strict + freeReq), leave freeOpt and withOther blank.
        optionButtons[0].performClick(nil)
        let reqField = fields.first { $0.identifier?.rawValue == "freeReq" }!
        reqField.stringValue = "required text"
        card.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: reqField))

        let submitReady = allButtons(in: card).first { $0.titleText == L10n.tr("Answer") }
        #expect(submitReady?.isEnabled == true)

        // Single-select interaction on withOther: click option X, then type custom text -> highlight clears.
        let withOtherOptX = allButtons(in: card).filter { $0.titleText.isEmpty }[2]
        withOtherOptX.performClick(nil)
        let selectedFill = optionCards(in: card)[2].fillColor

        let otherField = allTextFields(in: card).first { $0.identifier?.rawValue == "withOther" }!
        otherField.stringValue = "custom value"
        card.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: otherField))
        let unselectedFill = optionCards(in: card)[2].fillColor
        #expect(selectedFill != unselectedFill)

        // Click option Y -> clears custom text field and submits option Y.
        let withOtherOptY = allButtons(in: card).filter { $0.titleText.isEmpty }[3]
        withOtherOptY.performClick(nil)
        #expect(otherField.stringValue == "")

        allButtons(in: card).first { $0.titleText == L10n.tr("Answer") }?.performClick(nil)
        #expect(submitted == [["strict": "One", "freeReq": "required text", "withOther": "Y"]])
    }
}
