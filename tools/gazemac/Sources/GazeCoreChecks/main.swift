import Foundation

// Minimal check runner (the Command Line Tools' Swift Testing/XCTest setup
// is unreliable without Xcode). Run: swift run gazecore-checks

nonisolated(unsafe) var failures: [String] = []
nonisolated(unsafe) var currentTest = ""

func check(_ condition: @autoclosure () -> Bool, _ message: String = "",
           file: StaticString = #fileID, line: UInt = #line) {
    if !condition() { failures.append("\(currentTest): \(file):\(line) \(message)") }
}

func fail(_ message: String, file: StaticString = #fileID, line: UInt = #line) {
    failures.append("\(currentTest): \(file):\(line) \(message)")
}

let allChecks: [(String, () throws -> Void)] = [
    ("tunerLearnsFromMissedAndFalseWinks", tunerLearnsFromMissedAndFalseWinks),
    ("implicitLabelsOnlyInSafari", implicitLabelsOnlyInSafari),
    ("realLogWinksFireAndBlinksDont", realLogWinksFireAndBlinksDont),
    ("winkSurvivesBriefDip", winkSurvivesBriefDip),
    ("configMigrationDropsOldWinkThresholds", configMigrationDropsOldWinkThresholds),
    ("domSnapshotMapsToScreenAndMerges", domSnapshotMapsToScreenAndMerges),
    ("winkTrainingLearnsCoupledEyes", winkTrainingLearnsCoupledEyes),
    ("winkTrainingDetectsMirroredEyes", winkTrainingDetectsMirroredEyes),
    ("winkTrainingFailsWithoutWinks", winkTrainingFailsWithoutWinks),
    ("dimLightRaisedBaselineStillWorks", dimLightRaisedBaselineStillWorks),
    ("dimLightBlinkStillIgnored", dimLightBlinkStillIgnored),
    ("baselineDoesNotLearnFromWinks", baselineDoesNotLearnFromWinks),
    ("noveltyFlagsUnseenHeadPlacement", noveltyFlagsUnseenHeadPlacement),
    ("trainingBalancesHeadPlacements", trainingBalancesHeadPlacements),
    ("leftWinkFiresOnceWithOnsetBeforeClosure", leftWinkFiresOnceWithOnsetBeforeClosure),
    ("rightWink", rightWink),
    ("bilateralBlinkIsIgnored", bilateralBlinkIsIgnored),
    ("asymmetricBlinkOnsetIsIgnored", asymmetricBlinkOnsetIsIgnored),
    ("twitchShorterThanHoldIsIgnored", twitchShorterThanHoldIsIgnored),
    ("longWinkProducesSingleClick", longWinkProducesSingleClick),
    ("quickRepeatWinkInsideCooldownIsIgnored", quickRepeatWinkInsideCooldownIsIgnored),
    ("squintingOtherEyeRejects", squintingOtherEyeRejects),
    ("faceLostDuringWinkRejects", faceLostDuringWinkRejects),
    ("startsDisarmedUntilEyesSeenOpen", startsDisarmedUntilEyesSeenOpen),
    ("swapEyesMirrorsSides", swapEyesMirrorsSides),
    ("fixationUsesOnlySamplesBeforeOnset", fixationUsesOnlySamplesBeforeOnset),
    ("fixationKeepsLastClusterAfterSaccade", fixationKeepsLastClusterAfterSaccade),
    ("fixationNeedsEnoughSamples", fixationNeedsEnoughSamples),
    ("historyDropsOldSamples", historyDropsOldSamples),
    ("snapsToNearbyButtonWhenGazeIsJustOutside", snapsToNearbyButtonWhenGazeIsJustOutside),
    ("keepsRawPointInsideLargeTarget", keepsRawPointInsideLargeTarget),
    ("neighbouringTabsAreAmbiguous", neighbouringTabsAreAmbiguous),
    ("refusesToSnapOntoDestructiveTarget", refusesToSnapOntoDestructiveTarget),
    ("farAwayElementsLoseToRawBackground", farAwayElementsLoseToRawBackground),
    ("likelihoodIntegratesToAboutOneOverArea", likelihoodIntegratesToAboutOneOverArea),
    ("silenceIsOnlyWeakEvidence", silenceIsOnlyWeakEvidence),
    ("uiReactionIsStrongerPositive", uiReactionIsStrongerPositive),
    ("correctionGivesStrongPositiveAndNegative", correctionGivesStrongPositiveAndNegative),
    ("accidentalWinkIsNotTrainedOn", accidentalWinkIsNotTrainedOn),
    ("ambiguousOrOverlappingClicksAreExcluded", ambiguousOrOverlappingClicksAreExcluded),
    ("hugeTargetsAreUninformative", hugeTargetsAreUninformative),
    ("mappingRecoversDistortedGeometry", mappingRecoversDistortedGeometry),
    ("regionLabelsDoNotPullTowardCenters", regionLabelsDoNotPullTowardCenters),
    ("mappingExtrapolatesInsteadOfCollapsing", mappingExtrapolatesInsteadOfCollapsing),
    ("calibratorDeploysOnlyWhenHoldoutImproves", calibratorDeploysOnlyWhenHoldoutImproves),
    ("calibratorRefusesWithoutHoldout", calibratorRefusesWithoutHoldout),
    ("mappingSampleNormalizesToScreen", mappingSampleNormalizesToScreen),
    ("metricsCountFirstAttemptSuccess", metricsCountFirstAttemptSuccess),
    ("storeRoundTripsEncrypted", storeRoundTripsEncrypted),
]

var failedTests = 0
for (name, body) in allChecks {
    currentTest = name
    let before = failures.count
    do { try body() } catch { failures.append("\(name): threw \(error)") }
    let ok = failures.count == before
    if !ok { failedTests += 1 }
    print(ok ? "✔ \(name)" : "✘ \(name)")
}
for f in failures { print("  FAIL \(f)") }
print("\(allChecks.count - failedTests)/\(allChecks.count) checks passed")
exit(failedTests == 0 ? 0 : 1)
