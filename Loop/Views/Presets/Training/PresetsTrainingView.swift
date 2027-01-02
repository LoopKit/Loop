//
//  PresetsTrainingView.swift
//  Loop
//
//  Created by Cameron Ingham on 8/26/25.
//  Copyright © 2025 LoopKit Authors. All rights reserved.
//

import LoopKit
import LoopKitUI
import SwiftUI

/// Both interfaces show the same training, in the same words. Only its grounds, accents and buttons differ.
enum TrainingStyle {
    private static var isRedesign: Bool { LoopInterfacePreference.useRedesign }

    static func ground(of step: PresetsTraining.Step) -> Color {
        isRedesign ? LoopDesign.Palette.surface : step.contentBackground
    }

    /// A panel that stands out from the page.
    static var card: Color { isRedesign ? LoopDesign.Palette.surfaceRaised : Color(UIColor.systemBackground) }
    /// A panel the classic page sets a shade darker than itself.
    static var inset: Color { isRedesign ? LoopDesign.Palette.surfaceRaised : Color(UIColor.secondarySystemBackground) }
    static var accent: Color { isRedesign ? LoopDesign.Palette.accentInk : .accentColor }
    static var cornerRadius: CGFloat { isRedesign ? LoopDesign.Radius.lg : 10 }
    static var title: Font { isRedesign ? LoopDesign.Typeface.title : .largeTitle.bold() }
    static var showsTitleRule: Bool { !isRedesign }
}

private extension View {
    @ViewBuilder
    func trainingButton(isSecondary: Bool = false) -> some View {
        if LoopInterfacePreference.useRedesign {
            buttonStyle(.loopAction(isSecondary ? .quiet : .primary))
        } else {
            buttonStyle(ActionButtonStyle(isSecondary ? .secondary : .primary))
        }
    }
}

public struct PresetsTrainingView: View {

    @Environment(\.appName) private var appName
    @Environment(\.colorPalette) private var colorPalette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    
    @EnvironmentObject private var displayGlucosePreference: DisplayGlucosePreference
    
    @State private var training: PresetsTraining
    
    @State private var confirmDismiss: Bool = false
    @State private var showSkipToChapterSelector: Bool = false
    @State private var selectedMedia: MediaContent?
    
    private let trainingContent: [MediaContent]
    private let onComplete: (() -> Void)?
    
    public init(
        navigationPath: [PresetsTraining.Step] = [],
        startingAt: PresetsTraining.Chapter? = nil,
        trainingCompletionConfiguration: PresetsTraining.TrainingCompletionConfiguration,
        trainingContent: [MediaContent],
        onComplete: (() -> Void)? = nil
    ) {
        self.training = PresetsTraining(
            navigationPath: navigationPath,
            startingAt: startingAt,
            trainingCompletionConfiguration: trainingCompletionConfiguration
        )
        
        self.trainingContent = trainingContent
        self.onComplete = onComplete
    }
    
    @ViewBuilder
    private var closeButton: some View {
        Button("Close") {
            if training.trainingCompletion.isComplete {
                close()
            } else {
                confirmDismiss = true
            }
        }
    }
    
    public var body: some View {
        NavigationStack(path: $training.navigationPath) {
            stepView(training.startingAt.firstStep)
                .navigationDestination(for: PresetsTraining.Step.self) { step in
                    stepView(step)
                }
        }
        .environment(training)
        .interactiveDismissDisabled(!training.trainingCompletion.isComplete)
        .fullScreenCover(item: $selectedMedia) { media in
            MediaPlayerView(media: media)
        }
    }
    
    private func close() {
        dismiss()
    }

    @ViewBuilder
    private func ctaButtons(for cta: PresetsTraining.CTA) -> some View {
        switch cta {
        case .start:
            Button("Start Required Training") {
                training.next()
            }
            .trainingButton()
        case .continue:
            Button("Continue") {
                training.next()
            }
            .trainingButton()
        case .close:
            Button("Close") {
                close()
                training.trainingCompletion.completedChapters[.trainingComplete] = true
                onComplete?()
            }
            .trainingButton()
        case .closeOrContinue(let continueTo, let chapter):
            VStack(spacing: 12) {
                Button("Close Training") {
                    if training.trainingCompletion.completedChapters[chapter] != true {
                        training.trainingCompletion.completedChapters[chapter] = true
                    }

                    close()
                }
                .trainingButton(isSecondary: true)

                Button("Continue to \(continueTo)") {
                    training.next()
                }
                .trainingButton()
            }
        }
    }
    
    @ViewBuilder
    private func stepView(_ step: PresetsTraining.Step) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: 8) {
                    Text(step.title(appName: appName))
                        .font(TrainingStyle.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                        .onLongPressGesture {
                            guard training.trainingCompletion.allowDebugFeatures else {
                                return
                            }

                            showSkipToChapterSelector = true
                        }

                    if TrainingStyle.showsTitleRule {
                        Divider()
                    }
                }
                .padding(.bottom, 24)

                step.content(
                    appName: appName,
                    displayGlucosePreference: displayGlucosePreference,
                    colorPalette: colorPalette,
                    dynamicTypeSize: dynamicTypeSize,
                    trainingContent: trainingContent,
                    next: training.next,
                    onPlayMedia: { selectedMedia = $0 }
                )
                .padding(.bottom, 24)
                .padding(.horizontal, 16)

                if !step.references.isEmpty {
                    ReferencesView(step.references)
                        .padding(.bottom, 24)
                        .padding(.horizontal, 16)
                }

                if let cta = step.cta {
                    ctaButtons(for: cta)
                        .padding(.top, 8)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .background(TrainingStyle.ground(of: step).ignoresSafeArea(.all))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarHidden(false)
        .toolbar {
            if step != .trainingComplete {
                ToolbarItem(placement: .topBarTrailing) {
                    closeButton
                }
            }
        }
        .alert(isPresented: $confirmDismiss) {
            Alert(
                title: Text("End Training?"),
                message: Text("You'll have to restart this section and some features will be disabled until you complete the training."),
                primaryButton: .cancel(),
                secondaryButton: .destructive(Text("End"), action: { close() })
            )
        }
        .confirmationDialog("Skip to Chapter", isPresented: $showSkipToChapterSelector) {
            ForEach(PresetsTraining.Chapter.allCases, id: \.self) { chapter in
                Button {
                    dismiss()
                    training.trainingCompletion.complete(to: chapter)
                } label: {
                    chapter.title
                }
            }
        } message: {
            Text("Skip and complete training up to")
        }
    }
}
