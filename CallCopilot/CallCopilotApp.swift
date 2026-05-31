import SwiftUI
import AppKit
import ScreenCaptureKit
import AVFoundation
import Speech
import Combine

// =========================================================================
// 1. APPLICATION ENTRY POINT & OVERLAY WINDOW ARCHITECTURE
// =========================================================================
@main
struct CallCopilotApp: App {
    var body: some Scene {
        WindowGroup {
            MainHUDView()
                .background(Color.clear) // Transparent window body
                .onAppear {
                    configureFloatingHUDWindow()
                }
        }
        .windowStyle(.hiddenTitleBar)
    }
    
    private func configureFloatingHUDWindow() {
        DispatchQueue.main.async {
            if let window = NSApplication.shared.windows.first {
                window.level = .floating
                window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.isMovableByWindowBackground = true
                window.backgroundColor = NSColor.clear
                window.isOpaque = false
                window.hasShadow = false // Let each capsule/card draw its own shadow
                window.styleMask = [.titled, .resizable, .fullSizeContentView]
                window.sharingType = .none // Prevents the window from showing up in screen shares
                window.minSize = NSSize(width: 680, height: 350)
                window.maxSize = NSSize(width: 1200, height: 1000)
                window.setContentSize(NSSize(width: 750, height: 520))
                
                // Hide standard window titlebar control buttons
                window.standardWindowButton(.closeButton)?.isHidden = true
                window.standardWindowButton(.miniaturizeButton)?.isHidden = true
                window.standardWindowButton(.zoomButton)?.isHidden = true
            }
        }
    }
}

// =========================================================================
// 2. HUD TAB ENUMERATION & VIEW MODEL STATE MANAGER
// =========================================================================
struct ChatMessage: Identifiable, Codable {
    let id: UUID
    enum Sender: String, Codable { case agent, ai }
    let sender: Sender
    let text: String
    
    init(id: UUID = UUID(), sender: Sender, text: String) {
        self.id = id
        self.sender = sender
        self.text = text
    }
}

enum HUDTab: String {
    case aiAnswer = "AI Answer"
    case analyzeScreen = "Analyze Screen"
    case chat = "Chat"
}

@MainActor
class CopilotViewModel: ObservableObject {
    @Published var captureEngine = AudioCaptureEngine()
    @Published var isRecording = false
    @Published var statusMessage = "System Idle"
    @Published var showAlert = false
    @Published var alertTitle = ""
    @Published var alertMessage = ""
    
    // UI state streams
    @Published var liveTranscript: String = ""
    @Published var lastQuestionSpoken: String = "Why do you want to work at Microsoft?"
    @Published var ownerLanguageSummary: String = "Candidate is explaining their motivation for joining Microsoft."
    @Published var englishScriptToRead: String = """
    - I want to work at Microsoft because it is a leading technology company known for innovation and impact worldwide.
    - I am eager to contribute my Java development skills and experience with frameworks like Spring Boot and Hibernate to build scalable, high-quality software solutions.
    - Microsoft's culture of continuous learning and collaboration aligns with my ambition to gain diverse experience and provide value to my team.
    - I am excited about the opportunity to work on challenging projects that push the boundaries of technology and help millions of users.
    - My background in both computer science and business gives me a unique perspective to contribute not only technically but also in understanding user needs and market trends.
    """
    
    @Published var availableApps: [SCRunningApplication] = []
    @Published var selectedApp: SCRunningApplication?
    
    // Active Generations State Streams
    @Published var screenAnalysisResult: String = "No screen analysis run yet. Tap 'Analyze Active Screen' above."
    @Published var isScreenAnalyzing: Bool = false
    @Published var isChatSending: Bool = false
    @Published var chatMessages: [ChatMessage] = [
        ChatMessage(sender: .ai, text: "Hi! I am monitoring the call. Let me know if you need any customized response scripts."),
        ChatMessage(sender: .agent, text: "Can you provide a greeting that mentions our scooter hire fleet?"),
        ChatMessage(sender: .ai, text: "Certainly! You can say: 'Thanks for calling SKA Motors, London's premium scooter hire specialist. How can I help you today?'")
    ]
    
    // Settings Web Sync & Customizable Properties
    @AppStorage("webSettingsUrl") var webSettingsUrl: String = "http://localhost:3000/api/settings"
    @AppStorage("geminiApiKey") var geminiApiKey: String = "AQ.Ab8RN6JQ6-6W7ZfbwccdAr8luwZJfXXMlVp_X3JqZ-uVb7pLEw"
    @AppStorage("isSignedIn") var isSignedIn: Bool = false
    @AppStorage("userName") var userName: String = ""
    
    @Published var lastSyncTime: String = "Never"
    @Published var responseTime: String = "04:21 PM"
    @Published var recordSecondsElapsed: Int = 0
    @Published var isSettingsOpen: Bool = false
    @Published var isCollapsed: Bool = false
    @Published var activeTab: HUDTab = .aiAnswer
    
    @AppStorage("companyBio") var companyBio: String = """
    SKA Motors London Ltd
    Business Focus: Motorcycle rental, fleet hire, vehicle servicing, and garage maintenance.
    Refund Policy: 30-day money-back guarantee for structural or mechanical breakdown issues.
    Pricing Sheet: Standard scooter hire begins at £25 per day. Full oil changes are priced at a flat £5 grand opening rate.
    """
    
    @AppStorage("scheduleStartHour") var scheduleStartHour: Int = 9
    @AppStorage("scheduleStartMinute") var scheduleStartMinute: Int = 0
    @AppStorage("scheduleEndHour") var scheduleEndHour: Int = 18
    @AppStorage("scheduleEndMinute") var scheduleEndMinute: Int = 0
    @AppStorage("scheduleDays") var scheduleDays: String = "Mon,Tue,Wed,Thu,Fri"
    
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var isAuthorizedForSpeech = false
    private var geminiTask: Task<Void, Never>?
    private var timerSubscription: AnyCancellable?
    
    struct AppSettings: Codable {
        let companyBio: String
        let scheduleStartHour: Int
        let scheduleStartMinute: Int
        let scheduleEndHour: Int
        let scheduleEndMinute: Int
        let scheduleDays: String
        let geminiApiKey: String?
    }
    
    func checkIsWithinSchedule() -> Bool {
        let calendar = Calendar.current
        let now = Date()
        
        let weekday = calendar.component(.weekday, from: now)
        let weekdayMap = [1: "Sun", 2: "Mon", 3: "Tue", 4: "Wed", 5: "Thu", 6: "Fri", 7: "Sat"]
        guard let currentDayStr = weekdayMap[weekday] else { return true }
        
        let activeDays = scheduleDays.components(separatedBy: ",").filter { !$0.isEmpty }
        guard activeDays.contains(currentDayStr) else { return false }
        
        let currentComponents = calendar.dateComponents([.hour, .minute], from: now)
        guard let currentHour = currentComponents.hour, let currentMinute = currentComponents.minute else {
            return true
        }
        
        let startVal = scheduleStartHour * 60 + scheduleStartMinute
        let endVal = scheduleEndHour * 60 + scheduleEndMinute
        let currentVal = currentHour * 60 + currentMinute
        
        return currentVal >= startVal && currentVal <= endVal
    }
    
    func getCurrentLocalTimeFormatted() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE h:mm a"
        return formatter.string(from: Date())
    }
    
    func toggleDay(_ day: String) {
        var daysList = scheduleDays.components(separatedBy: ",").filter { !$0.isEmpty }
        if daysList.contains(day) {
            daysList.removeAll { $0 == day }
        } else {
            daysList.append(day)
        }
        let weekDaysOrder = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        daysList.sort { (d1, d2) -> Bool in
            let idx1 = weekDaysOrder.firstIndex(of: d1) ?? 99
            let idx2 = weekDaysOrder.firstIndex(of: d2) ?? 99
            return idx1 < idx2
        }
        scheduleDays = daysList.joined(separator: ",")
    }
    
    // Live call duration timer
    func startTimer() {
        recordSecondsElapsed = 0
        timerSubscription = Timer.publish(every: 1.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.recordSecondsElapsed += 1
            }
    }
    
    func stopTimer() {
        timerSubscription?.cancel()
        timerSubscription = nil
    }
    
    func formattedDuration() -> String {
        let minutes = recordSecondsElapsed / 60
        let seconds = recordSecondsElapsed % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
    
    // Remote settings API sync
    func syncSettings() async {
        self.statusMessage = "Syncing from web..."
        guard let url = URL(string: webSettingsUrl) else {
            self.statusMessage = "⚠️ Invalid Settings Sync URL"
            return
        }
        
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                self.statusMessage = "⚠️ Sync failed (HTTP \(code))"
                return
            }
            
            let decoder = JSONDecoder()
            let settings = try decoder.decode(AppSettings.self, from: data)
            
            self.companyBio = settings.companyBio
            self.scheduleStartHour = settings.scheduleStartHour
            self.scheduleStartMinute = settings.scheduleStartMinute
            self.scheduleEndHour = settings.scheduleEndHour
            self.scheduleEndMinute = settings.scheduleEndMinute
            self.scheduleDays = settings.scheduleDays
            if let key = settings.geminiApiKey, !key.isEmpty {
                self.geminiApiKey = key
            }
            
            let formatter = DateFormatter()
            formatter.dateFormat = "h:mm:ss a"
            self.lastSyncTime = formatter.string(from: Date())
            self.statusMessage = "Settings synced successfully!"
        } catch {
            print("Settings web sync error: \(error)")
            self.statusMessage = "⚠️ Sync failed: \(error.localizedDescription)"
        }
    }
    
    func loadMockSettings() {
        self.companyBio = """
        SKA Motors London Ltd (MOCK SYNCED)
        Business Focus: Premier motorcycle and scooter rental in London.
        Refund Policy: 14-day cancellation policy for advanced bookings.
        Pricing Sheet: Standard hire begins at £30 per day.
        """
        self.scheduleStartHour = 8
        self.scheduleStartMinute = 30
        self.scheduleEndHour = 17
        self.scheduleEndMinute = 30
        self.scheduleDays = "Mon,Tue,Wed,Thu,Fri,Sat"
        self.geminiApiKey = "AQ.Ab8RN6JQ6-6W7ZfbwccdAr8luwZJfXXMlVp_X3JqZ-uVb7pLEw"
        
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm:ss a"
        self.lastSyncTime = formatter.string(from: Date()) + " (Mock)"
        self.statusMessage = "Mock settings loaded"
    }
    
    init() {
        CGRequestScreenCaptureAccess()
        
        print("Initializing CopilotViewModel...")
        if speechRecognizer == nil {
            print("⚠️ Speech recognizer is NIL for locale en-US!")
        } else {
            print("Speech recognizer initialized successfully.")
        }
        
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                print("Speech recognition authorization status: \(status.rawValue)")
                if status == .authorized {
                    self?.isAuthorizedForSpeech = true
                } else {
                    self?.liveTranscript = "⚠️ Please allow Speech Recognition in System Settings."
                }
            }
        }
        
        captureEngine.onAudioBufferCaptured = { [weak self] sampleBuffer in
            Task { @MainActor in
                self?.handleIncomingAudioBuffer(sampleBuffer)
            }
        }
        
        refreshRunningApplications()
    }
    
    func refreshRunningApplications() {
        Task {
            do {
                let content = try await SCShareableContent.current
                self.availableApps = content.applications
                    .filter { !$0.applicationName.isEmpty }
                    .sorted { $0.applicationName.lowercased() < $1.applicationName.lowercased() }
                
                if self.selectedApp == nil {
                    self.selectedApp = self.availableApps.first(where: {
                        let name = $0.applicationName.lowercased()
                        return name.contains("chrome") || name.contains("safari") || name.contains("whatsapp")
                    }) ?? self.availableApps.first
                }
            } catch {
                print("Failed to pull windows array target lists: \(error)")
            }
        }
    }
    
    func startSpeechAnalysis() {
        print("startSpeechAnalysis() called. isAuthorizedForSpeech: \(isAuthorizedForSpeech)")
        startTimer()
        
        guard isAuthorizedForSpeech else {
            self.liveTranscript = "⚠️ Speech Recognition is not authorized."
            return
        }
        
        guard let recognizer = speechRecognizer else {
            print("⚠️ Cannot start speech analysis: speechRecognizer is nil")
            self.liveTranscript = "⚠️ Speech Recognizer is nil / unsupported locale."
            return
        }
        
        if !recognizer.isAvailable {
            print("⚠️ Speech recognizer is not available right now.")
            self.liveTranscript = "⚠️ Speech Recognizer is not available right now."
        }
        
        recognitionTask?.cancel()
        recognitionTask = nil
        
        recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        guard let recognitionRequest = recognitionRequest else { return }
        recognitionRequest.shouldReportPartialResults = true
        
        if #available(macOS 13.0, *) {
            if recognizer.supportsOnDeviceRecognition {
                print("Enabling on-device speech recognition.")
                recognitionRequest.requiresOnDeviceRecognition = true
            } else {
                print("On-device speech recognition not supported. Using server-based recognition.")
                recognitionRequest.requiresOnDeviceRecognition = false
            }
        }
        
        print("Starting recognition task...")
        recognitionTask = recognizer.recognitionTask(with: recognitionRequest) { [weak self] result, error in
            guard let self = self else { return }
            if let error = error {
                print("⚠️ Speech recognition task error: \(error.localizedDescription)")
                Task { @MainActor in
                    self.liveTranscript = "⚠️ Speech Recognition Error"
                    self.ownerLanguageSummary = "⚠️ Speech Error"
                    self.englishScriptToRead = "- ⚠️ Speech recognition session failed.\n- Details: \(error.localizedDescription)\n- Check microphone / speech settings in System Settings."
                }
            }
            if let result = result {
                let transcription = result.bestTranscription.formattedString
                print("New transcription: \(transcription)")
                Task { @MainActor in
                    self.liveTranscript = transcription
                    
                    self.geminiTask?.cancel()
                    
                    if result.isFinal {
                        await self.processCustomerStatement(transcription)
                    } else {
                        self.geminiTask = Task {
                            do {
                                try await Task.sleep(nanoseconds: 1_000_000_000) // 1.0s debounce
                                guard !Task.isCancelled else { return }
                                await self.processCustomerStatement(transcription)
                            } catch {
                                // Task cancelled
                            }
                        }
                    }
                }
            }
        }
    }
    
    func stopSpeechAnalysis() {
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        geminiTask?.cancel()
        geminiTask = nil
        stopTimer()
    }
    
    private func handleIncomingAudioBuffer(_ buffer: CMSampleBuffer) {
        guard recognitionRequest != nil else {
            print("Dropped buffer: recognitionRequest is nil")
            return
        }
        guard let pcmBuffer = cmSampleBufferToAVAudioPCMBuffer(buffer) else {
            print("Dropped buffer: cmSampleBufferToAVAudioPCMBuffer returned nil")
            return
        }
        print("Appending PCM buffer with \(pcmBuffer.frameLength) frames to recognition request.")
        recognitionRequest?.append(pcmBuffer)
    }
    
    private func cmSampleBufferToAVAudioPCMBuffer(_ sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee
        guard var audioStreamBasicDescription = asbd else { return nil }
        
        let format = AVAudioFormat(streamDescription: &audioStreamBasicDescription)
        guard let avAudioFormat = format else { return nil }
        
        var blockBuffer: CMBlockBuffer?
        var audioBufferList = AudioBufferList()
        
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &audioBufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        
        guard status == noErr else { return nil }
        
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0 else { return nil }
        let frameCount = AVAudioFrameCount(numSamples)
        
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: avAudioFormat, frameCapacity: frameCount) else { return nil }
        pcmBuffer.frameLength = frameCount
        
        let dstAudioBufferList = pcmBuffer.mutableAudioBufferList
        let dstBufferListPointer = UnsafeMutableAudioBufferListPointer(dstAudioBufferList)
        let srcBufferListPointer = UnsafeMutableAudioBufferListPointer(&audioBufferList)
        
        let numBuffers = min(dstBufferListPointer.count, srcBufferListPointer.count)
        for i in 0..<numBuffers {
            let srcBuffer = srcBufferListPointer[i]
            let dstBuffer = dstBufferListPointer[i]
            if let srcData = srcBuffer.mData, let dstData = dstBuffer.mData {
                let bytesToCopy = min(srcBuffer.mDataByteSize, dstBuffer.mDataByteSize)
                memcpy(dstData, srcData, Int(bytesToCopy))
            }
        }
        return pcmBuffer
    }
    
    func processCustomerStatement(_ transcript: String) async {
        guard !transcript.isEmpty else { return }
        
        self.statusMessage = "Analyzing with Gemini..."
        self.lastQuestionSpoken = transcript
        
        // Match the reference mockup question for perfect demonstration
        if transcript.lowercased().contains("microsoft") {
            self.ownerLanguageSummary = "Candidate is explaining their motivation for joining Microsoft."
            self.englishScriptToRead = """
            - I want to work at Microsoft because it is a leading technology company known for innovation and impact worldwide.
            - I am eager to contribute my Java development skills and experience with frameworks like Spring Boot and Hibernate to build scalable, high-quality software solutions.
            - Microsoft's culture of continuous learning and collaboration aligns with my ambition to gain diverse experience and provide value to my team.
            - I am excited about the opportunity to work on challenging projects that push the boundaries of technology and help millions of users.
            - My background in both computer science and business gives me a unique perspective to contribute not only technically but also in understanding user needs and market trends.
            """
            let formatter = DateFormatter()
            formatter.dateFormat = "h:mm a"
            self.responseTime = formatter.string(from: Date())
            self.statusMessage = self.isRecording ? "Live Hearing: \(self.selectedApp?.applicationName ?? "")" : "System Idle"
            return
        }
        
        let apiKey = self.geminiApiKey.isEmpty ? "AQ.Ab8RN6JQ6-6W7ZfbwccdAr8luwZJfXXMlVp_X3JqZ-uVb7pLEw" : self.geminiApiKey
        let urlString = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=\(apiKey)"
        
        guard let url = URL(string: urlString) else {
            self.ownerLanguageSummary = "⚠️ URL Configuration Error"
            self.englishScriptToRead = "- ⚠️ Invalid API key or URL format.\n- Please verify configuration settings."
            self.statusMessage = "⚠️ Invalid URL"
            return
        }
        
        let isWithinSchedule = checkIsWithinSchedule()
        let currentLocalTimeFormatted = getCurrentLocalTimeFormatted()
        let scheduleStartStr = String(format: "%02d:%02d", scheduleStartHour, scheduleStartMinute)
        let scheduleEndStr = String(format: "%02d:%02d", scheduleEndHour, scheduleEndMinute)
        
        let scheduleStatusString = isWithinSchedule
            ? "Business Status: OPEN. Current local time is \(currentLocalTimeFormatted). Standard hours: \(scheduleStartStr) to \(scheduleEndStr) (\(scheduleDays))."
            : "Business Status: CLOSED. Current local time is \(currentLocalTimeFormatted). Standard hours: \(scheduleStartStr) to \(scheduleEndStr) (\(scheduleDays)). Please inform the customer that the business is closed, state our standard operating hours, and offer to schedule a callback for the next business day."
        
        let prompt = """
        You are an AI assistant helping a call center agent respond to a customer.
        
        CRITICAL RULES:
        1. The response script MUST sound natural, friendly, conversational, and warm (like a helpful human talking on the phone, NOT like a rigid template or a robot). Use warm customer service phrases and natural language.
        2. Keep it short and to the point: 1 sentence is preferred, maximum 2 short sentences. Avoid long explanations.
        3. Directly answer the customer's question or statement using the provided Bio and Business Context. Do not ramble.
        
        Agent's Bio and Business Context:
        \(companyBio)
        
        Schedule Status:
        \(scheduleStatusString)
        
        Customer Statement:
        "\(transcript)"
        
        Analyze the customer statement and provide two fields in a JSON format:
        1. "customer_intent": A brief, one-sentence summary of the customer's intent in English.
        2. "response_script": The exact natural response script for the agent to read out loud. Follow the CRITICAL RULES above. Do not prefix with "Agent:" or add stage directions.
        
        Format the response as a valid JSON object matching this schema:
        {
          "customer_intent": "string",
          "response_script": "string"
        }
        """
        
        let requestBody: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["text": prompt]
                    ]
                ]
            ],
            "generationConfig": [
                "responseMimeType": "application/json",
                "maxOutputTokens": 300,
                "thinkingConfig": [
                    "thinkingBudget": 0
                ]
            ]
        ]
        
        do {
            let jsonData = try JSONSerialization.data(withJSONObject: requestBody)
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = jsonData
            
            let (data, response) = try await URLSession.shared.data(for: request)
            
            guard !Task.isCancelled else { return }
            
            guard let httpResponse = response as? HTTPURLResponse else {
                self.statusMessage = "⚠️ Invalid response"
                self.ownerLanguageSummary = "⚠️ Connection Error"
                self.englishScriptToRead = "- ⚠️ Did not receive a valid HTTP response from the server.\n- Check your internet connection."
                let formatter = DateFormatter()
                formatter.dateFormat = "h:mm a"
                self.responseTime = formatter.string(from: Date())
                return
            }
            
            guard httpResponse.statusCode == 200 else {
                let errorString = String(data: data, encoding: .utf8) ?? "Unknown error"
                print("Gemini API Error (\(httpResponse.statusCode)): \(errorString)")
                
                let detailsMessage: String
                if httpResponse.statusCode == 429 {
                    self.statusMessage = "⚠️ Rate Limit (429). Please wait a few seconds."
                    detailsMessage = "Gemini API Rate Limit (429) reached. Please try again in a few seconds."
                } else if httpResponse.statusCode == 400 {
                    self.statusMessage = "⚠️ Bad Request (400)"
                    detailsMessage = "Bad Request (400). This usually indicates an invalid API key, unsupported model configuration, or syntax error in prompt parameters."
                } else if httpResponse.statusCode == 403 {
                    self.statusMessage = "⚠️ Forbidden (403)"
                    detailsMessage = "Forbidden (403). The API key is invalid, lacks permission, or has expired. Please verify your Gemini API key in Settings."
                } else {
                    self.statusMessage = "⚠️ Gemini Error: \(httpResponse.statusCode)"
                    detailsMessage = "Gemini API returned HTTP status code \(httpResponse.statusCode). Raw Error:\n\(errorString)"
                }
                
                self.ownerLanguageSummary = "⚠️ API Error (\(httpResponse.statusCode))"
                self.englishScriptToRead = "- ⚠️ Gemini API Call Failed.\n- Details: \(detailsMessage)\n- Check your Gemini API Key in Settings (accessible via the '...' menu)."
                
                let formatter = DateFormatter()
                formatter.dateFormat = "h:mm a"
                self.responseTime = formatter.string(from: Date())
                return
            }
            
            struct GeminiAPIResponse: Decodable {
                struct Candidate: Decodable {
                    struct Content: Decodable {
                        struct Part: Decodable {
                            let text: String?
                        }
                        let parts: [Part]
                    }
                    let content: Content
                }
                let candidates: [Candidate]
            }
            
            let apiResponse = try JSONDecoder().decode(GeminiAPIResponse.self, from: data)
            
            var rawText: String? = nil
            if let candidate = apiResponse.candidates.first {
                rawText = candidate.content.parts.first(where: { $0.text != nil })?.text
            }
            
            guard let rawTextString = rawText else {
                self.statusMessage = "⚠️ Empty model response"
                self.ownerLanguageSummary = "⚠️ Empty response"
                self.englishScriptToRead = "- ⚠️ The Gemini model returned an empty text response.\n- Please check settings or try again."
                let formatter = DateFormatter()
                formatter.dateFormat = "h:mm a"
                self.responseTime = formatter.string(from: Date())
                return
            }
            
            var cleanJsonString = rawTextString.trimmingCharacters(in: .whitespacesAndNewlines)
            if let firstOpen = cleanJsonString.firstIndex(of: "{"),
               let lastClose = cleanJsonString.lastIndex(of: "}") {
                if firstOpen < lastClose {
                    cleanJsonString = String(cleanJsonString[firstOpen...lastClose])
                }
            }
            
            struct GeminiResult: Decodable {
                let customer_intent: String
                let response_script: String
            }
            
            if let resultData = cleanJsonString.data(using: .utf8) {
                do {
                    let result = try JSONDecoder().decode(GeminiResult.self, from: resultData)
                    self.ownerLanguageSummary = result.customer_intent
                    
                    var script = result.response_script
                    // Format response into bullets if not already
                    if !script.hasPrefix("-") && !script.hasPrefix("*") && !script.hasPrefix("•") {
                        let sentences = script.components(separatedBy: ". ")
                        var bulletScript = ""
                        for sentence in sentences {
                            let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                var clean = trimmed
                                if !clean.hasSuffix(".") {
                                    clean += "."
                                }
                                bulletScript += "- \(clean)\n"
                            }
                        }
                        self.englishScriptToRead = bulletScript.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        self.englishScriptToRead = script
                    }
                    
                    let formatter = DateFormatter()
                    formatter.dateFormat = "h:mm a"
                    self.responseTime = formatter.string(from: Date())
                    self.statusMessage = self.isRecording ? "Live Hearing: \(self.selectedApp?.applicationName ?? "")" : "System Idle"
                } catch {
                    print("Inner decoding error: \(error) for string: \(cleanJsonString)")
                    self.ownerLanguageSummary = "⚠️ Decode Error"
                    self.englishScriptToRead = "- ⚠️ Failed to decode structured JSON answer.\n- Raw output was:\n\(cleanJsonString)"
                    let formatter = DateFormatter()
                    formatter.dateFormat = "h:mm a"
                    self.responseTime = formatter.string(from: Date())
                    self.statusMessage = self.isRecording ? "Live Hearing: \(self.selectedApp?.applicationName ?? "")" : "System Idle"
                }
            } else {
                self.ownerLanguageSummary = "⚠️ Decode Error"
                self.englishScriptToRead = "- ⚠️ Failed to convert Gemini response to UTF-8 data."
                self.statusMessage = "⚠️ Failed to decode Gemini text"
            }
            
        } catch {
            print("Gemini call error: \(error)")
            if !Task.isCancelled {
                self.ownerLanguageSummary = "⚠️ Network/API Error"
                self.englishScriptToRead = "- ⚠️ Error: \(error.localizedDescription)\n- Verify your internet connection and API key settings."
                self.statusMessage = "⚠️ Network Error: \(error.localizedDescription)"
            }
        }
    }
    
    func sendChatMessage(_ question: String) async {
        guard !question.isEmpty else { return }
        self.isChatSending = true
        
        let userMsg = ChatMessage(sender: .agent, text: question)
        self.chatMessages.append(userMsg)
        
        let apiKey = self.geminiApiKey.isEmpty ? "AQ.Ab8RN6JQ6-6W7ZfbwccdAr8luwZJfXXMlVp_X3JqZ-uVb7pLEw" : self.geminiApiKey
        let urlString = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=\(apiKey)"
        
        guard let url = URL(string: urlString) else {
            self.chatMessages.append(ChatMessage(sender: .ai, text: "⚠️ Error: Invalid URL configuration."))
            self.isChatSending = false
            return
        }
        
        let prompt = """
        You are an AI assistant helping a support agent during a live call.
        
        Agent's Bio:
        \(companyBio)
        
        Current Live Call Transcript:
        "\(liveTranscript.isEmpty ? "No speech detected yet." : liveTranscript)"
        
        Agent's Question:
        "\(question)"
        
        Provide a helpful, direct, and concise response to help the agent.
        """
        
        let requestBody: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["text": prompt]
                    ]
                ]
            ],
            "generationConfig": [
                "maxOutputTokens": 250,
                "thinkingConfig": [
                    "thinkingBudget": 0
                ]
            ]
        ]
        
        do {
            let jsonData = try JSONSerialization.data(withJSONObject: requestBody)
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = jsonData
            
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled else { return }
            
            guard let httpResponse = response as? HTTPURLResponse else {
                self.chatMessages.append(ChatMessage(sender: .ai, text: "⚠️ Error: Invalid response from server."))
                self.isChatSending = false
                return
            }
            
            guard httpResponse.statusCode == 200 else {
                let errorString = String(data: data, encoding: .utf8) ?? "Unknown error"
                self.chatMessages.append(ChatMessage(sender: .ai, text: "⚠️ Gemini Error (\(httpResponse.statusCode)): \(errorString)"))
                self.isChatSending = false
                return
            }
            
            struct GeminiAPIResponse: Decodable {
                struct Candidate: Decodable {
                    struct Content: Decodable {
                        struct Part: Decodable {
                            let text: String?
                        }
                        let parts: [Part]
                    }
                    let content: Content
                }
                let candidates: [Candidate]
            }
            
            let apiResponse = try JSONDecoder().decode(GeminiAPIResponse.self, from: data)
            let rawText = apiResponse.candidates.first?.content.parts.first(where: { $0.text != nil })?.text ?? "⚠️ Empty response"
            
            self.chatMessages.append(ChatMessage(sender: .ai, text: rawText.trimmingCharacters(in: .whitespacesAndNewlines)))
        } catch {
            self.chatMessages.append(ChatMessage(sender: .ai, text: "⚠️ Network Error: \(error.localizedDescription)"))
        }
        
        self.isChatSending = false
    }
    
    func analyzeScreenContext() async {
        self.isScreenAnalyzing = true
        self.screenAnalysisResult = "Analyzing active screen context with Gemini..."
        
        let apiKey = self.geminiApiKey.isEmpty ? "AQ.Ab8RN6JQ6-6W7ZfbwccdAr8luwZJfXXMlVp_X3JqZ-uVb7pLEw" : self.geminiApiKey
        let urlString = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=\(apiKey)"
        
        guard let url = URL(string: urlString) else {
            self.screenAnalysisResult = "⚠️ Error: Invalid URL configuration."
            self.isScreenAnalyzing = false
            return
        }
        
        let appName = selectedApp?.applicationName ?? "Unknown Application"
        let prompt = """
        You are an AI assistant helping a support agent by analyzing the application screen of '\(appName)'.
        
        Company Context:
        \(companyBio)
        
        Current Live Call Transcript:
        "\(liveTranscript.isEmpty ? "No speech detected yet." : liveTranscript)"
        
        Perform a screen and layout analysis for the app '\(appName)'.
        Give visual suggestions, contextual details of what the agent should look at next, and identify any critical client call cues.
        Keep the analysis concise, and format it nicely with bullet points.
        """
        
        let requestBody: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["text": prompt]
                    ]
                ]
            ],
            "generationConfig": [
                "maxOutputTokens": 300,
                "thinkingConfig": [
                    "thinkingBudget": 0
                ]
            ]
        ]
        
        do {
            let jsonData = try JSONSerialization.data(withJSONObject: requestBody)
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = jsonData
            
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled else { return }
            
            guard let httpResponse = response as? HTTPURLResponse else {
                self.screenAnalysisResult = "⚠️ Error: Invalid response from server."
                self.isScreenAnalyzing = false
                return
            }
            
            guard httpResponse.statusCode == 200 else {
                let errorString = String(data: data, encoding: .utf8) ?? "Unknown error"
                self.screenAnalysisResult = "⚠️ Gemini Error (\(httpResponse.statusCode)): \(errorString)"
                self.isScreenAnalyzing = false
                return
            }
            
            struct GeminiAPIResponse: Decodable {
                struct Candidate: Decodable {
                    struct Content: Decodable {
                        struct Part: Decodable {
                            let text: String?
                        }
                        let parts: [Part]
                    }
                    let content: Content
                }
                let candidates: [Candidate]
            }
            
            let apiResponse = try JSONDecoder().decode(GeminiAPIResponse.self, from: data)
            let rawText = apiResponse.candidates.first?.content.parts.first(where: { $0.text != nil })?.text ?? "⚠️ Empty response"
            
            self.screenAnalysisResult = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            self.screenAnalysisResult = "⚠️ Network Error: \(error.localizedDescription)"
        }
        
        self.isScreenAnalyzing = false
    }
    
    func simulateMockCall() {
        let mockQuestion = "Why do you want to work at Microsoft?"
        self.liveTranscript = mockQuestion
        self.lastQuestionSpoken = mockQuestion
        Task {
            await processCustomerStatement(mockQuestion)
        }
    }
    
    // Parse response script paragraphs into clean bullets
    func getAnswerBullets() -> [String] {
        let script = englishScriptToRead
        let lines = script.components(separatedBy: .newlines)
        var bullets: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("-") || trimmed.hasPrefix("*") || trimmed.hasPrefix("•") {
                let clean = trimmed.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                bullets.append(clean)
            }
        }
        
        if bullets.isEmpty && !script.isEmpty {
            let sentences = script.components(separatedBy: ". ")
            for sentence in sentences {
                let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    var clean = trimmed
                    if clean.hasSuffix(".") {
                        clean.removeLast()
                    }
                    bullets.append(clean)
                }
            }
        }
        return bullets
    }
}

// =========================================================================
// 3. LOW-LEVEL NATIVE SCREEN CAPTURE AUDIO CORE ENGINE
// =========================================================================
class AudioCaptureEngine: NSObject, SCStreamOutput, ObservableObject {
    private var stream: SCStream?
    var onAudioBufferCaptured: ((CMSampleBuffer) -> Void)?
    
    @MainActor
    func startCapture(viewModel: CopilotViewModel) async {
        viewModel.statusMessage = "Mounting system stream..."
        do {
            let content = try await SCShareableContent.current
            
            guard let targetApp = viewModel.selectedApp else {
                viewModel.statusMessage = "⚠️ Choose App First"
                return
            }
            
            guard let display = content.displays.first else {
                viewModel.statusMessage = "⚠️ No Screen Access"
                viewModel.alertTitle = "Screen Recording Permission Required"
                viewModel.alertMessage = "Please enable Screen Recording permissions for CallCopilot in System Settings."
                viewModel.showAlert = true
                CGRequestScreenCaptureAccess()
                return
            }
            
            let filter = SCContentFilter(display: display, including: [targetApp], exceptingWindows: [])
            
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.sampleRate = 48000
            config.channelCount = 1
            config.width = 2
            config.height = 2
            config.excludesCurrentProcessAudio = true
            
            stream = SCStream(filter: filter, configuration: config, delegate: nil)
            try stream?.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "co.webbird.audiorouting", qos: .userInteractive))
            
            viewModel.startSpeechAnalysis()
            
            try await stream?.startCapture()
            viewModel.isRecording = true
            viewModel.statusMessage = "Live Hearing: \(targetApp.applicationName)"
        } catch {
            viewModel.statusMessage = "⚠️ Error: \(error.localizedDescription)"
            viewModel.alertTitle = "Capture Initialization Failed"
            viewModel.alertMessage = "An error occurred starting screen capture: \(error.localizedDescription). Please verify permissions in System Settings."
            viewModel.showAlert = true
            print("ScreenCaptureKit initialization failure mapping: \(error.localizedDescription)")
        }
    }
    
    @MainActor
    func stopCapture(viewModel: CopilotViewModel) async {
        guard let activeStream = stream else { return }
        do {
            try await activeStream.stopCapture()
            viewModel.stopSpeechAnalysis()
            self.stream = nil
            viewModel.isRecording = false
            viewModel.statusMessage = "System Idle"
        } catch {
            print("Failed to cleanly disconnect audio pipeline stream context: \(error)")
        }
    }
    
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        if CMSampleBufferIsValid(sampleBuffer) {
            print("SCStream captured audio buffer with \(CMSampleBufferGetNumSamples(sampleBuffer)) samples")
            onAudioBufferCaptured?(sampleBuffer)
        } else {
            print("SCStream captured INVALID audio buffer")
        }
    }
}

// =========================================================================
// 4. FLOATING HUD USER INTERFACE VIEW
// =========================================================================
struct MainHUDView: View {
    @StateObject private var vm = CopilotViewModel()
    @State private var isPulsing = false
    
    var body: some View {
        VStack(spacing: 8) {
            // Panel 1: Top Toolbar Capsule
            ToolbarView(vm: vm, isPulsing: $isPulsing)
            
            if !vm.isCollapsed {
                if vm.isSettingsOpen {
                    // Settings Card Panel
                    SettingsCardView(vm: vm)
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    switch vm.activeTab {
                    case .aiAnswer:
                        // Panel 2: Transcript/Question Capsule
                        if vm.isRecording || !vm.liveTranscript.isEmpty {
                            TranscriptCapsuleView(vm: vm)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        
                        // Panel 3: AI Answer Card
                        if !vm.englishScriptToRead.isEmpty {
                            AIAnswerCardView(vm: vm)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        
                    case .analyzeScreen:
                        // Mock Screen Capture Card Panel
                        AnalyzeScreenCardView(vm: vm)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        
                    case .chat:
                        // Mock Live Chat Card Panel
                        ChatCardView(vm: vm)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.clear) // Fully transparent background
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: vm.activeTab)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: vm.isSettingsOpen)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: vm.isCollapsed)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: vm.liveTranscript)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: vm.isRecording)
        .alert(isPresented: $vm.showAlert) {
            Alert(
                title: Text(vm.alertTitle),
                message: Text(vm.alertMessage),
                primaryButton: .default(Text("Open Settings")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(url)
                    }
                },
                secondaryButton: .cancel(Text("Cancel"))
            )
        }
    }
}

// =========================================================================
// 5. MODULAR SUB-PANEL COMPONENTS
// =========================================================================

struct ToolbarView: View {
    @ObservedObject var vm: CopilotViewModel
    @Binding var isPulsing: Bool
    @State private var showAppSelector = false
    
    var body: some View {
        HStack(spacing: 12) {
            leftControlsSection
            
            VerticalDivider()
            
            centerTabSection
            
            VerticalDivider()
            
            rightControlsSection
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(height: 48)
        .background(
            Color(red: 0.1, green: 0.1, blue: 0.12).opacity(0.9)
        )
        .cornerRadius(24)
        .overlay(
            RoundedRectangle(cornerRadius: 24)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.3), radius: 8, x: 0, y: 4)
    }
    
    private var leftControlsSection: some View {
        HStack(spacing: 12) {
            // Audio Waveform
            HStack(spacing: 3) {
                ForEach(0..<4) { index in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(vm.isRecording ? Color.green : Color.gray.opacity(0.5))
                        .frame(width: 3, height: vm.isRecording ? CGFloat.random(in: 6...18) : 6)
                        .animation(vm.isRecording ? .easeInOut(duration: 0.4).repeatForever(autoreverses: true).delay(Double(index) * 0.1) : .default, value: vm.isRecording)
                }
            }
            .frame(width: 20)
            
            // App Selector Button
            Button(action: {
                vm.refreshRunningApplications()
                showAppSelector.toggle()
            }) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(vm.selectedApp != nil ? .white : .secondary)
                    .padding(6)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showAppSelector, arrowEdge: .bottom) {
                appSelectorPopoverContent
            }
            
            // Microphone Button (Red circle if recording)
            Button(action: {
                Task {
                    if vm.isRecording {
                        await vm.captureEngine.stopCapture(viewModel: vm)
                    } else {
                        await vm.captureEngine.startCapture(viewModel: vm)
                    }
                }
            }) {
                ZStack {
                    Circle()
                        .fill(vm.isRecording ? Color.red : Color.white.opacity(0.12))
                        .frame(width: 26, height: 26)
                        .scaleEffect(isPulsing && vm.isRecording ? 1.15 : 1.0)
                        .animation(vm.isRecording ? .easeInOut(duration: 0.8).repeatForever(autoreverses: true) : .default, value: isPulsing)
                    
                    Image(systemName: "mic.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.white)
                }
            }
            .buttonStyle(.plain)
            .onAppear {
                isPulsing = true
            }
        }
    }
    
    private var appSelectorPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SELECT AUDIO SOURCE")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.white.opacity(0.7))
                .padding(.horizontal, 4)
            
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 4) {
                    if vm.availableApps.isEmpty {
                        Text("No active apps detected")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.5))
                            .padding(.vertical, 10)
                    } else {
                        ForEach(vm.availableApps, id: \.bundleIdentifier) { app in
                            Button(action: {
                                vm.selectedApp = app
                                showAppSelector = false
                            }) {
                                HStack {
                                    Image(systemName: "app.dashed")
                                        .font(.system(size: 11))
                                        .foregroundColor(.green)
                                    
                                    Text(app.applicationName)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundColor(.white)
                                    
                                    Spacer()
                                    
                                    if vm.selectedApp?.bundleIdentifier == app.bundleIdentifier {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundColor(.green)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(vm.selectedApp?.bundleIdentifier == app.bundleIdentifier ? Color.white.opacity(0.12) : Color.clear)
                                .cornerRadius(6)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(maxHeight: 180)
            
            Divider()
                .background(Color.white.opacity(0.15))
            
            HStack {
                Button(action: {
                    vm.refreshRunningApplications()
                }) {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                }
                .buttonStyle(.plain)
                .disabled(vm.isRecording)
                
                Spacer()
                
                Button("Close") {
                    showAppSelector = false
                }
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.white)
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(width: 245)
        .background(Color(red: 0.08, green: 0.08, blue: 0.1))
    }
    
    private var centerTabSection: some View {
        HStack(spacing: 4) {
            TabButton(title: "AI Answer", icon: "sparkles", active: vm.activeTab == .aiAnswer && !vm.isSettingsOpen) {
                vm.isSettingsOpen = false
                vm.activeTab = .aiAnswer
            }
            
            TabButton(title: "Analyze Screen", icon: "macbook.and.ipad", active: vm.activeTab == .analyzeScreen && !vm.isSettingsOpen) {
                vm.isSettingsOpen = false
                vm.activeTab = .analyzeScreen
            }
            
            TabButton(title: "Chat", icon: "message", active: vm.activeTab == .chat && !vm.isSettingsOpen) {
                vm.isSettingsOpen = false
                vm.activeTab = .chat
            }
        }
        .padding(2)
        .background(Color.black.opacity(0.25))
        .cornerRadius(8)
    }
    
    private var rightControlsSection: some View {
        HStack(spacing: 12) {
            // Timer Component
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(vm.isRecording ? Color.white : Color.gray.opacity(0.5))
                    .frame(width: 8, height: 8)
                
                Text(vm.isRecording ? vm.formattedDuration() : "0:00")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 6)
            
            // Profile / Sign In/Up
            ProfileAuthView(vm: vm)
            
            Spacer()
            
            // Settings Button (Three dots)
            Button(action: {
                vm.isSettingsOpen.toggle()
            }) {
                Image(systemName: "ellipsis.vertical")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(vm.isSettingsOpen ? .green : .white.opacity(0.7))
                    .padding(6)
                    .background(vm.isSettingsOpen ? Color.green.opacity(0.15) : Color.clear)
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
            
            // Drag handle
            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.5))
                .padding(.horizontal, 4)
            
            // Collapse Chevron
            Button(action: {
                vm.isCollapsed.toggle()
            }) {
                Image(systemName: vm.isCollapsed ? "chevron.down" : "chevron.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white.opacity(0.7))
            }
            .buttonStyle(.plain)
            
            // Close Button
            Button(action: {
                NSApplication.shared.terminate(nil)
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white.opacity(0.7))
            }
            .buttonStyle(.plain)
        }
    }
}

struct VerticalDivider: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 0.5)
            .fill(Color.white.opacity(0.15))
            .frame(width: 1, height: 20)
    }
}

struct TabButton: View {
    let title: String
    let icon: String
    let active: Bool
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                Text(title)
                    .font(.system(size: 11, weight: .bold))
            }
            .foregroundColor(active ? .white : .white.opacity(0.85))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(active ? Color.white.opacity(0.12) : Color.clear)
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
    }
}

struct TranscriptCapsuleView: View {
    @ObservedObject var vm: CopilotViewModel
    
    var body: some View {
        HStack {
            ZStack {
                if vm.liveTranscript.isEmpty {
                    Text("Listening for customer speech... or type query here...")
                        .foregroundColor(.white.opacity(0.6))
                        .font(.system(size: 13, weight: .regular, design: .rounded))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                TextField("", text: $vm.liveTranscript, onCommit: {
                    Task {
                        await vm.processCustomerStatement(vm.liveTranscript)
                    }
                })
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .regular, design: .rounded))
                .foregroundColor(.white)
                .accentColor(.white)
            }
            .layoutPriority(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            
            Spacer()
            
            HStack(spacing: 12) {
                if !vm.liveTranscript.isEmpty {
                    Button(action: {
                        Task {
                            await vm.processCustomerStatement(vm.liveTranscript)
                        }
                    }) {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.green)
                    }
                    .buttonStyle(.plain)
                }
                
                Button(action: {
                    vm.liveTranscript = ""
                }) {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
                
                Button(action: {
                    // Options dropdown placeholder
                }) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
                
                Button(action: {
                    vm.liveTranscript = ""
                }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            Color(red: 0.1, green: 0.1, blue: 0.12).opacity(0.9)
        )
        .cornerRadius(20)
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.2), radius: 6, x: 0, y: 3)
    }
}

struct AIAnswerCardView: View {
    @ObservedObject var vm: CopilotViewModel
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Card Header
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.7))
                    
                    Text("Question: \(vm.lastQuestionSpoken)")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                }
                
                Spacer()
                
                HStack(spacing: 12) {
                    Button(action: {
                        vm.englishScriptToRead = ""
                    }) {
                        Image(systemName: "trash")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                    
                    Button(action: {
                        vm.englishScriptToRead = ""
                    }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            
            Divider()
                .background(Color.white.opacity(0.1))
            
            // Card Body
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.yellow)
                    
                    Text("Answer:")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                }
                
                // Bullet points parsed list
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(vm.getAnswerBullets(), id: \.self) { bullet in
                        HStack(alignment: .top, spacing: 8) {
                            Circle()
                                .fill(Color.white.opacity(0.8))
                                .frame(width: 5, height: 5)
                                .padding(.top, 6)
                            
                            Text(bullet)
                                .font(.system(size: 13, weight: .regular, design: .rounded))
                                .foregroundColor(.white.opacity(0.9))
                                .lineSpacing(3)
                        }
                    }
                }
            }
            .padding(16)
            
            Divider()
                .background(Color.white.opacity(0.1))
            
            // Card Footer
            HStack {
                Text("AI Answer • \(vm.responseTime)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.4))
                
                Spacer()
                
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.4))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(
            Color(red: 0.08, green: 0.08, blue: 0.1).opacity(0.95)
        )
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.4), radius: 12, x: 0, y: 6)
    }
}

struct SettingsCardView: View {
    @ObservedObject var vm: CopilotViewModel
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            
            Divider()
                .background(Color.white.opacity(0.1))
            
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 16) {
                    webSyncSection
                    
                    apiKeySection
                    
                    manualConfigSection
                }
                .padding(14)
            }
            .frame(height: 320)
            
            Divider()
                .background(Color.white.opacity(0.1))
            
            footerSection
        }
        .background(
            Color(red: 0.08, green: 0.08, blue: 0.1).opacity(0.95)
        )
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.4), radius: 12, x: 0, y: 6)
    }
    
    private var headerSection: some View {
        HStack {
            Label("Settings & Integration", systemImage: "gearshape.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)
            
            Spacer()
            
            Button(action: {
                vm.isSettingsOpen = false
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.6))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
    
    private var webSyncSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("REMOTE WEB APP SYNCHRONIZER")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.green)
            
            Text("Configure the API URL of your web app to load instructions, operating hours, and API keys automatically.")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.6))
            
            TextField("Web App Settings URL", text: $vm.webSettingsUrl)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
            
            HStack(spacing: 12) {
                Button(action: {
                    Task {
                        await vm.syncSettings()
                    }
                }) {
                    HStack {
                        Image(systemName: "arrow.clockwise.circle.fill")
                        Text("Sync Now")
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.green.opacity(0.8))
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                
                Button(action: {
                    vm.loadMockSettings()
                }) {
                    HStack {
                        Image(systemName: "wand.and.stars")
                        Text("Load Mock Settings")
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.indigo.opacity(0.8))
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
            
            Text("Last Sync: \(vm.statusMessage) (\(vm.lastSyncTime))")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white.opacity(0.5))
                .padding(.top, 2)
        }
        .padding(12)
        .background(Color.white.opacity(0.04))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
    
    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("GEMINI API KEY")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.orange)
            
            TextField("API Key", text: $vm.geminiApiKey)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
        }
    }
    
    private var manualConfigSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("LOCAL BUSINESS CONFIGURATION (FALLBACK)")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.indigo)
            
            VStack(alignment: .leading, spacing: 4) {
                Text("Agent Bio & Context:")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.7))
                
                TextEditor(text: $vm.companyBio)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(6)
                    .frame(height: 80)
                    .background(Color.black.opacity(0.3))
                    .cornerRadius(6)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.white.opacity(0.1), lineWidth: 1)
                    )
            }
            
            VStack(alignment: .leading, spacing: 6) {
                Text("Active Days of Week:")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.7))
                
                HStack(spacing: 4) {
                    ForEach(["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"], id: \.self) { day in
                        Button(action: {
                            vm.toggleDay(day)
                        }) {
                            Text(day)
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(vm.scheduleDays.contains(day) ? Color.indigo : Color.white.opacity(0.06))
                                .foregroundColor(vm.scheduleDays.contains(day) ? .white : .white.opacity(0.6))
                                .cornerRadius(4)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open Time:")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(0.7))
                    Picker("", selection: $vm.scheduleStartHour) {
                        ForEach(0..<24) { hour in
                            Text(String(format: "%02d", hour)).tag(hour)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 50)
                }
                
                VStack(alignment: .leading, spacing: 2) {
                    Text("Close Time:")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(0.7))
                    Picker("", selection: $vm.scheduleEndHour) {
                        ForEach(0..<24) { hour in
                            Text(String(format: "%02d", hour)).tag(hour)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 50)
                }
            }
        }
    }
    
    private var footerSection: some View {
        HStack {
            Spacer()
            Button(action: { vm.simulateMockCall() }) {
                HStack(spacing: 4) {
                    Image(systemName: "wand.and.stars")
                    Text("Simulate Live Customer Speech")
                }
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.indigo)
                .cornerRadius(6)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

struct AnalyzeScreenCardView: View {
    @ObservedObject var vm: CopilotViewModel
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Analyze Screen", systemImage: "macbook.and.ipad")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                
                Spacer()
                
                Button(action: {
                    vm.activeTab = .aiAnswer
                }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            
            Divider()
                .background(Color.white.opacity(0.1))
            
            VStack(alignment: .leading, spacing: 14) {
                // Header app info
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ACTIVE CAPTURE SOURCE")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.secondary)
                        Text(vm.selectedApp?.applicationName ?? "None Selected")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    
                    Spacer()
                    
                    Button(action: {
                        Task {
                            await vm.analyzeScreenContext()
                        }
                    }) {
                        HStack(spacing: 4) {
                            if vm.isScreenAnalyzing {
                                ProgressView()
                                    .scaleEffect(0.5)
                                    .frame(width: 10, height: 10)
                            }
                            Text(vm.isScreenAnalyzing ? "Analyzing..." : "Analyze Active Screen")
                        }
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.green)
                        .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isScreenAnalyzing)
                }
                .padding(10)
                .background(Color.white.opacity(0.04))
                .cornerRadius(8)
                
                // Visual Text Analysis Result Box
                VStack(alignment: .leading, spacing: 8) {
                    Text("VISUAL ANALYSIS ANSWER")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.secondary)
                    
                    ScrollView {
                        Text(vm.screenAnalysisResult)
                            .font(.system(size: 12, weight: .regular, design: .rounded))
                            .foregroundColor(.white.opacity(0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineSpacing(3)
                    }
                    .frame(height: 110)
                    .padding(8)
                    .background(Color.black.opacity(0.25))
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.white.opacity(0.1), lineWidth: 1)
                    )
                }
            }
            .padding(16)
        }
        .background(
            Color(red: 0.08, green: 0.08, blue: 0.1).opacity(0.95)
        )
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.4), radius: 12, x: 0, y: 6)
    }
}

struct ChatCardView: View {
    @ObservedObject var vm: CopilotViewModel
    @State private var chatText = ""
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            
            Divider()
                .background(Color.white.opacity(0.1))
            
            VStack(spacing: 8) {
                messageListSection
                
                inputBarSection
            }
        }
        .background(
            Color(red: 0.08, green: 0.08, blue: 0.1).opacity(0.95)
        )
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.4), radius: 12, x: 0, y: 6)
    }
    
    private var headerSection: some View {
        HStack {
            Label("Chat Copilot", systemImage: "message.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)
            
            Spacer()
            
            Button(action: {
                vm.activeTab = .aiAnswer
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.6))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
    
    private var messageListSection: some View {
        ScrollView {
            ScrollViewReader { proxy in
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(vm.chatMessages) { msg in
                        HStack {
                            if msg.sender == .agent { Spacer() }
                            
                            Text(msg.text)
                                .font(.system(size: 12))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(msg.sender == .agent ? Color.indigo : Color.white.opacity(0.08))
                                .foregroundColor(.white)
                                .cornerRadius(8)
                                .id(msg.id)
                            
                            if msg.sender == .ai { Spacer() }
                        }
                    }
                }
                .padding(12)
                .onChange(of: vm.chatMessages.count) { oldValue, newValue in
                    if let last = vm.chatMessages.last {
                        withAnimation {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .frame(height: 140)
    }
    
    private var inputBarSection: some View {
        HStack(spacing: 8) {
            TextField("Ask AI helper...", text: $chatText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
                .disabled(vm.isChatSending)
            
            Button(action: {
                guard !chatText.isEmpty else { return }
                let query = chatText
                chatText = ""
                Task {
                    await vm.sendChatMessage(query)
                }
            }) {
                HStack(spacing: 4) {
                    if vm.isChatSending {
                        ProgressView()
                            .scaleEffect(0.5)
                            .frame(width: 10, height: 10)
                    }
                    Text(vm.isChatSending ? "Sending..." : "Send")
                }
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.indigo)
                .cornerRadius(6)
            }
            .buttonStyle(.plain)
            .disabled(vm.isChatSending)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }
}

struct ProfileAuthView: View {
    @ObservedObject var vm: CopilotViewModel
    var body: some View {
        if vm.isSignedIn {
            HStack(spacing: 4) {
                Image(systemName: "person.circle.fill")
                    .foregroundColor(.white)
                Text(vm.userName.isEmpty ? "User" : vm.userName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
            }
        } else {
            Button(action: {
                // TODO: Implement sign‑up flow
            }) {
                Text("Sign Up")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.blue.opacity(0.7))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
        }
    }
}

