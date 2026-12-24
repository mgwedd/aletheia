import XCTest

final class ChatSpec: AcceptanceCase {
    func test_CHAT_01() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])

        let ask = desk.askTab(of: session)

        then(ask.pane).showsTheEmptyPrompt()
    }

    func test_CHAT_02() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.pausesOnTheFirstRequest(writing: "She is sleeping")
        let ask = desk.askTab(of: session)

        ask.ask("How is she sleeping?")
        try await ask.waitUntilShowing("She is sleeping")

        then(ask.pane).showsQuestionAsBubble("How is she sleeping?")
        then(ask.pane).streamsWithStop()

        desk.model.moveOn()
        try await ask.waitUntilIdle()
        then(ask.pane).showsAnswer("She is sleeping")
    }

    func test_CHAT_03() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.fallback("She is sleeping a little better.")
        let ask = desk.askTab(of: session)

        ask.ask("How is she sleeping?")
        try await ask.waitUntilIdle()

        then(ask.pane).showsNoReadLine()
    }

    func test_CHAT_04() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.pausesOnTheFirstRequest(writing: "She is sleeping")
        let ask = desk.askTab(of: session)
        ask.ask("How is she sleeping?")
        try await ask.waitUntilShowing("She is sleeping")

        ask.stop()
        try await ask.waitUntilIdle()

        then(ask.pane).keepsAnswerSoFar("She is sleeping")
    }

    func test_CHAT_05() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.pausesOnTheFirstRequest(writing: "Noted.")
        let notes = desk.notesTab(of: session)
        notes.generate()
        try await notes.waitUntilWriting()
        let ask = desk.askTab(of: session)

        ask.ask("How are things?")
        then(ask.pane).isWaitingWithCancel()

        ask.cancelWaiting()
        then(ask.pane).doesNotShowQuestion("How are things?")

        desk.model.release()
        try await notes.waitUntilIdle()
    }

    func test_CHAT_06() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.fallback("She said it was poor.")
        let ask = desk.askTab(of: session)
        ask.ask("What did she say about sleep?")
        try await ask.waitUntilIdle()

        given.appRelaunched()

        let reopened = given.assistantDesk(model: desk.model).askTab(of: session)
        then(reopened.pane).showsEarlierExchange(question: "What did she say about sleep?", answer: "She said it was poor.")
    }

    func test_CHAT_07() async throws {
        try pending("the dictation draft lives in the composer's view state and the speech engine is a system service; no fake is wired into the Ask tab")
    }

    func test_CHAT_08() async throws {
        try pending("opening the Ask about window is a view action with no seam in the acceptance layer")
    }

    func test_CHAT_09() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        _ = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        let chat = desk.patientChat(of: jane)

        for question in ["First question?", "Second question?", "Third question?"] {
            chat.startNewThread()
            chat.ask(question)
            try await chat.waitUntilIdle()
        }

        then(chat).listsThreadsNewestFirst(["Third question?", "Second question?", "First question?"])

        given.appRelaunched()

        let reopened = given.assistantDesk(model: desk.model).patientChat(of: jane)
        then(reopened).listsThreadsNewestFirst(["Third question?", "Second question?", "First question?"])
    }

    func test_CHAT_10() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let chat = desk.patientChat(of: jane)

        try when.removePatient(jane)

        then(chat).showsPatientGone()
    }

    func test_CHAT_11() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        _ = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"), daysAgo: 7)
        _ = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"))
        desk.model.fallback("Her sleep has improved since the spring [S1].")
        let chat = desk.patientChat(of: jane)

        chat.ask("How has sleep changed across sessions?")
        try await chat.waitUntilIdle()

        then(chat.pane).citesSessionsByDateWithASourcesLine()
    }

    func test_CHAT_12() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        _ = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"), daysAgo: 7)
        _ = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"))
        desk.model.fallback("Her sleep has improved.")
        let chat = desk.patientChat(of: jane)
        chat.chooseEffort(.focus)

        chat.ask("How has sleep changed across sessions?")
        try await chat.waitUntilIdle()

        then(chat.pane).readLineNamesSessionsAndEffort(sessions: 2, .focus)
    }

    func test_CHAT_13() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.fallback("She said it was poor.")
        desk.model.summarizesConversation(as: "Earlier: sleep was poor.")
        let ask = desk.askTab(of: session)
        ask.ask("What did she say about sleep?")
        try await ask.waitUntilIdle()
        ask.ask("And about work?")
        try await ask.waitUntilIdle()

        ask.compact()
        try await ask.waitUntilIdle()

        then(ask.pane).showsCompactedCardReplacingEarlier()
    }

    func test_CHAT_14() async throws {
        try pending("the Diagram and Source toggle is drawn by the diagram view with no seam in the acceptance layer")
    }

    func test_CHAT_15() async throws {
        try pending("the code block's Copy button and its Copied feedback are view state with no seam in the acceptance layer")
    }

    func test_CHAT_16() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.hasNoModelDownloaded()
        let ask = desk.askTab(of: session)

        ask.ask("What did she say about sleep?")
        let alert = try await ask.waitForAlert()

        then(alert).isAnAIAlert()
        then(ask.pane).showsQuestionAsBubble("What did she say about sleep?")

        desk.model.clearRules()
        desk.model.fallback("She said it was poor.")
        try desk.askAgain(alert)
        try await ask.waitUntilIdle()

        then(ask.pane).showsQuestionOnlyOnce("What did she say about sleep?")
        then(ask.pane).showsAnswer("She said it was poor.")
    }

    func test_CHAT_17() async throws {
        try pending("the right-click menu of a thread in the Chats list is a view with no seam in the acceptance layer")
    }

    func test_CHAT_18() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])

        desk.askTab(of: session).chooseEffort(.focus)
        desk.patientChat(of: jane).chooseEffort(.fast)
        desk.notesTab(of: session).chooseEffort(.fast)

        then(desk).keepsEfforts(ask: .focus, patient: .fast, notes: .fast)
    }

    func test_CHAT_19() async throws {
        let desk = given.assistantDesk()
        let session = try desk.session(of: try await given.patient(named: "Jane Doe"), saying: [.you("Hello."), .client("Hi.")])
        let line = "Jane worries about her mother's health."
        desk.writeInMyNotes(line, for: session)
        let ask = desk.askTab(of: session)

        ask.ask("What have I noted about Jane?")

        then(ask.pane).answeredAtOnce(quoting: line)
        then(ask.pane).saysTheAINeverReadsMyNotes()
        then(desk.model).wasNeverAsked()
    }

    func test_CHAT_20() async throws {
        let desk = given.assistantDesk()
        let session = try desk.session(
            of: try await given.patient(named: "Jane Doe"),
            transcript: AssistantDesk.transcript(minutes: 45, about: "sleep"))
        desk.model.readsPromptInParts(3, thenWrites: "She is sleeping a little better.")
        let ask = desk.askTab(of: session)

        ask.ask("What was said about sleep?")
        for part in 1...3 {
            try await ask.waitForStatus(startingWith: part < 3 ? Copy.readingPart(part, of: 3) : Copy.analyzing)
            then(ask.pane).hasNoAnswerYet()
            desk.model.moveOn()
        }
        try await ask.waitForStatus(startingWith: Copy.preparingTheAnswer)
        then(ask.pane).hasNoAnswerYet()
        desk.model.moveOn()
        try await ask.waitUntilIdle()

        then(ask.pane).showsAnswer("She is sleeping a little better.")
    }

    func test_CHAT_21() async throws {
        // That Compact sits on the effort bar, and the notice under the question box, is layout: checked by the UI test.
        let desk = given.assistantDesk()
        let session = try desk.session(of: try await given.patient(named: "Jane Doe"), saying: [.you("Hello."), .client("Hi.")])
        let ask = desk.askTab(of: session)
        ask.ask("How are things?")
        try await ask.waitUntilIdle()

        then(ask.pane).offersCompact()
        then(ask.pane).showsTheAccuracyNotice()
    }

    func test_CHAT_22() async throws {
        let desk = given.assistantDesk()
        let session = try desk.session(
            of: try await given.patient(named: "Jane Doe"),
            transcript: AssistantDesk.transcript(minutes: 45, about: "sleep"))
        desk.model.summarizesConversation(as: "Earlier: sleep was discussed.")
        desk.model.answersPastAQuarterOfTheWindow()
        let ask = desk.askTab(of: session)

        ask.ask("What was said about sleep?")
        try await ask.waitUntilIdle()
        then(ask.pane).hasNotCompacted()

        ask.ask("And about work?")
        try await ask.waitUntilIdle()

        then(ask.pane).compactedBefore(answering: "And about work?")
    }

    func test_CHAT_23() async throws {
        let desk = given.assistantDesk()
        let session = try desk.session(
            of: try await given.patient(named: "Jane Doe"),
            transcript: AssistantDesk.transcript(minutes: 45, about: "sleep"))
        desk.model.failsToSummarize()
        desk.model.answersPastAQuarterOfTheWindow()
        let ask = desk.askTab(of: session)
        ask.ask("What was said about sleep?")
        try await ask.waitUntilIdle()

        ask.ask("And about work?")
        try await ask.waitUntilIdle()

        then(ask.pane).hasNotCompacted()
        then(ask.pane).neverAsked("And about work?")
        then(ask.pane).hasInTheBox("And about work?")
    }

    func test_CHAT_24() async throws {
        then(when.dragChatsListEdge(by: 60)).movesTheListBy(60)
        then(when.dragChatsListEdge(by: -20)).movesTheListBy(-20)
        then(when.dragChatsListEdge(by: 5000)).staysUsable()
        then(when.dragChatsListEdge(by: -5000)).staysUsable()
    }

    func test_CHAT_25() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.fallback("She said it was poor.")
        let ask = desk.askTab(of: session)
        ask.ask("What did she say about sleep?")
        try await ask.waitUntilIdle()
        ask.ask("And about work?")
        try await ask.waitUntilIdle()

        ask.clear()

        then(ask.pane).isEmpty()
        then(ask.pane).showsTheEmptyPrompt()

        given.appRelaunched()

        let reopened = given.assistantDesk(model: desk.model).askTab(of: session)
        then(reopened.pane).isEmpty()
    }

    func test_CHAT_26() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        _ = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.fallback("She said it was poor.")
        let chat = desk.patientChat(of: jane)
        for question in ["First question?", "Second question?"] {
            chat.startNewThread()
            chat.ask(question)
            try await chat.waitUntilIdle()
        }

        chat.clearOpenThread()

        then(chat.pane).isEmpty()
        then(chat).listsThreadsNewestFirst([Copy.newChatTitle, "First question?"])

        given.appRelaunched()

        let reopened = given.assistantDesk(model: desk.model).patientChat(of: jane)
        then(reopened).listsThreadsNewestFirst([Copy.newChatTitle, "First question?"])
    }

    func test_CHAT_27() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        _ = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.fallback("She said it was poor.")
        let chat = desk.patientChat(of: jane)
        for question in ["First question?", "Second question?"] {
            chat.startNewThread()
            chat.ask(question)
            try await chat.waitUntilIdle()
        }

        chat.deleteAllChats()

        then(chat).listsNoThreads()
        then(chat.pane).isEmpty()

        given.appRelaunched()

        then(given.assistantDesk(model: desk.model).patientChat(of: jane)).listsNoThreads()
    }

    func test_CHAT_28() async throws {
        let desk = given.assistantDesk()
        let session = try desk.session(of: try await given.patient(named: "Jane Doe"), saying: [.you("Hello."), .client("Hi.")])
        desk.model.fallback("## Sleep\nShe said it was poor.\n\n- Wakes at 3am\n- Naps after lunch\n\n> I'm always tired.")
        let ask = desk.askTab(of: session)
        ask.ask("What did she say about sleep?")
        try await ask.waitUntilIdle()

        then(ask.pane).selectsAcrossTheAnswer(["Sleep", "She said it was poor.", "Wakes at 3am", "Naps after lunch", "I'm always tired."])
    }

    func test_CHAT_29() async throws {
        // That the control sits beside the effort on the bar is layout: checked by the UI test.
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])

        for bar in [desk.askTab(of: session).depthControl, desk.patientChat(of: jane).depthControl] {
            then(bar).offersTheDepths()
            then(bar).hasChosen(.natural)
        }
    }

    func test_CHAT_30() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])

        desk.setAskDepth(.concise)
        let ask = desk.askTab(of: session)
        let chat = desk.patientChat(of: jane)
        then(ask.depthControl).hasChosen(.concise)
        then(chat.depthControl).hasChosen(.concise)

        ask.chooseDepth(.detailed)
        then(ask.depthControl).hasChosen(.detailed)
        then(desk).keepsAskDepthSetting(.concise)
    }

    func test_CHAT_31() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"))
        desk.model.fallback("She is sleeping a little better.")
        let ask = desk.askTab(of: session)
        let chat = desk.patientChat(of: jane)

        for depth in [Depth.concise, .natural, .detailed] {
            ask.chooseDepth(depth)
            ask.ask("How is she sleeping?")
            try await ask.waitUntilIdle()
            then(desk.model).wasAskedToAnswer(at: depth)

            chat.chooseDepth(depth)
            chat.ask("How is she sleeping?")
            try await chat.waitUntilIdle()
            then(desk.model).wasAskedToAnswer(at: depth)
        }
        then(desk.model).capsEveryDepthAlike()
    }

    func test_CHAT_32() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"))
        desk.model.fallback("She slept badly most nights, and talked about it at length.")
        let ask = desk.askTab(of: session)
        let chat = desk.patientChat(of: jane)

        for tab in [ask.ask, chat.ask] {
            tab("How did she sleep?")
        }
        try await ask.waitUntilIdle()
        try await chat.waitUntilIdle()

        ask.ask("What did she say about work?")
        try await ask.waitUntilIdle()
        then(desk.model).wasToldToAnswerOnItsOwnTerms("What did she say about work?", after: "How did she sleep?")

        chat.ask("What did she say about work?")
        try await chat.waitUntilIdle()
        then(desk.model).wasToldToAnswerOnItsOwnTerms("What did she say about work?", after: "How did she sleep?")
    }

    func test_CHAT_33() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        let noteMenu = desk.notesTab(of: session).depthMenu

        then(desk.askTab(of: session).depthControl).matchesTheNoteMenu(noteMenu)
        then(desk.patientChat(of: jane).depthControl).matchesTheNoteMenu(noteMenu)
    }

    func test_CHAT_34() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"))
        desk.model.fallback("She is sleeping a little better.")
        let notes = desk.notesTab(of: session)
        let ask = desk.askTab(of: session)
        let chat = desk.patientChat(of: jane)

        for depth in [Depth.concise, .natural, .detailed] {
            try await notes.generate(depth, at: .normal)
            ask.chooseDepth(depth)
            ask.ask("How is she sleeping?")
            try await ask.waitUntilIdle()
            then(desk.model).gaveNoteAndAnswerTheSameKindOfLimit(depth)

            chat.chooseDepth(depth)
            chat.ask("How is she sleeping?")
            try await chat.waitUntilIdle()
            then(desk.model).gaveNoteAndAnswerTheSameKindOfLimit(depth)
        }
    }

    func test_CHAT_35() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"))
        desk.model.fallback(ModelMarkers.reply("She said it was poor."))
        desk.model.summarizesConversation(as: ModelMarkers.reply("Earlier: sleep was poor."))
        let ask = desk.askTab(of: session)
        let chat = desk.patientChat(of: jane)

        ask.ask("What did she say about sleep?")
        try await ask.waitUntilIdle()
        then(ask.pane).showsAnswer("She said it was poor.")
        then(ask.pane).showsNoReasoningOrMarkers()

        ask.ask("And about work?")
        try await ask.waitUntilIdle()
        ask.compact()
        try await ask.waitUntilIdle()
        then(ask.pane).showsSummary("Earlier: sleep was poor.")
        then(ask.pane).showsNoReasoningOrMarkers()
        ask.ask("And about the move?")
        try await ask.waitUntilIdle()

        chat.startNewThread()
        chat.ask("What did she say about sleep?")
        try await chat.waitUntilIdle()
        chat.ask("And about work?")
        try await chat.waitUntilIdle()
        then(chat.pane).showsNoReasoningOrMarkers()
        chat.compact()
        try await chat.waitUntilIdle()
        then(chat.pane).showsNoReasoningOrMarkers()

        then(desk.model).wasSentNoReasoningOrMarkers()

        given.appRelaunched()

        let reopened = given.assistantDesk(model: desk.model)
        then(reopened.askTab(of: session).pane).showsNoReasoningOrMarkers()
        then(reopened.patientChat(of: jane).pane).showsNoReasoningOrMarkers()
    }

    func test_CHAT_36() async throws {
        // That the answers keep their width and nothing overlaps is layout: checked by the UI test.
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.fallback("She said it was poor.")
        desk.model.summarizesConversationSlowly(as: "Earlier: sleep was poor.")
        let ask = desk.askTab(of: session)
        ask.ask("What did she say about sleep?")
        try await ask.waitUntilIdle()
        ask.ask("And about work?")
        try await ask.waitUntilIdle()

        ask.compact()
        try await ask.waitUntilShowing("Earlier: sleep was poor.")

        then(ask.pane).showsTheCardBelowTheAnswers(4)

        desk.model.moveOn()
        try await ask.waitUntilIdle()

        then(ask.pane).showsCompactedCardReplacingEarlier()
    }

    func test_CHAT_37() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"))
        desk.model.fallback("She said it was poor.")
        desk.model.runsOutOfRoomSummarizing(after: "Earlier: sleep was")
        let ask = desk.askTab(of: session)
        let chat = desk.patientChat(of: jane)
        ask.ask("What did she say about sleep?")
        try await ask.waitUntilIdle()
        ask.ask("And about work?")
        try await ask.waitUntilIdle()
        chat.startNewThread()
        chat.ask("What did she say about sleep?")
        try await chat.waitUntilIdle()
        chat.ask("And about work?")
        try await chat.waitUntilIdle()
        let askedBefore = ask.pane
        let chattedBefore = chat.pane

        ask.compact()
        let askAlert = try await ask.waitForAlert()
        try await ask.waitUntilIdle()
        chat.compact()
        let chatAlert = try await chat.waitForAlert()
        try await chat.waitUntilIdle()

        then(askAlert).saysTheSummaryDidNotFinish()
        then(chatAlert).saysTheSummaryDidNotFinish()
        then(ask.pane).isAsItWas(askedBefore)
        then(chat.pane).isAsItWas(chattedBefore)
        then(desk.model).wasAskedToSummarize()

        given.appRelaunched()

        let reopened = given.assistantDesk(model: desk.model)
        then(reopened.askTab(of: session).pane).isAsItWas(askedBefore)
        then(reopened.patientChat(of: jane).pane).isAsItWas(chattedBefore)
    }

    func test_CHAT_38() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"))
        desk.model.fallback("Sleep came up first, then work.")
        let earlier = ["What were the main themes?", "What coping strategies came up?", "How did she sleep?", "What did she say about work?"]
        let last = "What homework was agreed?"

        let ask = desk.askTab(of: session)
        let chat = desk.patientChat(of: jane)
        ask.chooseDepth(.concise)
        chat.chooseDepth(.concise)

        for (tab, idle) in [(ask.ask, ask.waitUntilIdle), (chat.ask, chat.waitUntilIdle)] {
            for question in earlier + [last] {
                tab(question)
                try await idle()
            }
            then(desk.model).wasAskedToAnswer(at: .concise)
            then(desk.model).remindedOfTheDepthNextToTheQuestion(.concise, last)
            then(desk.model).wasToldToWriteToYouOnceAndOnlyWhatWasAgreed()
        }
    }

    func test_CHAT_39() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("How did the week go?"), .client("The quiet in the new flat keeps me up.")])
        desk.model.fallback("She said the new flat is too quiet to sleep.")
        desk.model.summarizesConversation(as: "Asked what the session was about: sleep in the new flat.")
        let ask = desk.askTab(of: session)
        ask.ask("What was the session about?")
        try await ask.waitUntilIdle()

        ask.compact()
        try await ask.waitUntilIdle()

        then(desk.model).wasAskedToSummarizeOnly(
            question: "What was the session about?", answer: "She said the new flat is too quiet to sleep.",
            notTheTranscript: "The quiet in the new flat keeps me up.")
        then(ask.pane).showsCompactedCardReplacingEarlier()
    }

    func test_CHAT_48() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, transcript: AssistantDesk.transcript(minutes: 10, about: "sleep"))
        desk.model.fallback("She said it was poor.")
        desk.model.runsOutOfRoom(whenAsked: "Question: What about sleep?", after: "She sleeps badly when")
        desk.model.breaksOff(whenAsked: "Question: What about work?", after: "Work has been")
        let ask = desk.askTab(of: session)
        let chat = desk.patientChat(of: jane)

        for question in ["What about sleep?", "What about work?"] {
            ask.ask(question)
            try await ask.waitUntilIdle()
            try await ask.waitForANotice(startingWith: Copy.answerStoppedEarly)
            then(ask.pane).saysTheAnswerStoppedEarly()
            chat.ask(question)
            try await chat.waitUntilIdle()
            try await chat.waitForANotice(startingWith: Copy.answerStoppedEarly)
            then(chat.pane).saysTheAnswerStoppedEarly()
        }
        then(ask.pane).keepsAnswerSoFar("Work has been")

        ask.ask("How did the week go?")
        try await ask.waitUntilIdle()
        then(ask.pane).showsAnswer("She said it was poor.")
        then(ask.pane).saysNothingAboutStoppingEarly()
    }

    func test_CHAT_49() async throws {
        let desk = given.assistantDesk()
        let jane = try await given.patient(named: "Jane Doe")
        let session = try desk.session(of: jane, saying: [.you("Hello."), .client("Hi.")])
        desk.model.fallback("She said it was poor.")

        // A session's Ask tab, left and opened again.
        desk.model.pausesOnTheFirstRequest(writing: "She is sleeping")
        let left = desk.askTab(of: session)
        left.ask("What about sleep?")
        try await left.waitUntilShowing("She is sleeping")

        let back = desk.askTab(of: session)
        then(back.pane).showsQuestionAsBubble("What about sleep?")
        then(back.pane).streamsWithStop()

        desk.model.release()
        try await back.waitUntilIdle()
        back.ask("What about work?")
        try await back.waitUntilIdle()

        let later = desk.askTab(of: session)
        then(later.pane).showsEarlierExchange(question: "What about sleep?", answer: "She is sleeping")
        then(later.pane).showsEarlierExchange(question: "What about work?", answer: "She said it was poor.")
        later.clear()
        then(desk.askTab(of: session).pane).isEmpty()

        // The patient's chat window, closed and opened again.
        desk.model.pausesOnTheFirstRequest(writing: "She is sleeping")
        let closed = desk.patientChat(of: jane)
        closed.chooseEffort(.fast)
        closed.ask("What about sleep?")
        try await closed.waitUntilShowing("She is sleeping")

        let window = desk.patientChat(of: jane)
        then(window.pane).showsQuestionAsBubble("What about sleep?")
        then(window.pane).streamsWithStop()

        desk.model.release()
        try await window.waitUntilIdle()
        window.ask("What about work?")
        try await window.waitUntilIdle()

        let reopened = desk.patientChat(of: jane)
        then(reopened.pane).showsEarlierExchange(question: "What about sleep?", answer: "She is sleeping")
        then(reopened.pane).showsEarlierExchange(question: "What about work?", answer: "She said it was poor.")
    }
}
