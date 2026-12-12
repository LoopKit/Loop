import Foundation
import LoopCore
import LoopKit
import Testing
@testable import Loop

@MainActor
struct CarbEntryViewModelTests {
    private let suiteName = "CarbEntryViewModelTests.\(UUID())"

    @Test(arguments: [
        ("12.34567", "en_US", 12.34567 as Double?),
        ("12.", "en_US", 12),
        ("12,34567", "de_DE", 12.34567),
        ("١٢٫٣٤٥٦٧", "ar_EG", 12.34567),
        ("1,234.5", "en_US", 1234.5),
        ("", "en_US", nil),
        ("12.3.4", "en_US", nil),
        ("12g", "en_US", nil),
        ("NaN", "en_US", nil)
    ])
    func parsesCompleteLocalizedAmounts(text: String, locale: String, expected: Double?) {
        let format = CarbAmountFormatStyle(locale: Locale(identifier: locale))
        #expect((try? format.parse(text)) == expected)
    }

    @Test(arguments: [(23.456, 23.5), (23.44, 23.4), (0.05, 0.1)])
    func bolusReceivesRoundedAmount(entered: Double, rounded: Double) throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let delegate = MockBolusEntryViewModelDelegate()
        let model = CarbEntryViewModel(delegate: delegate, userDefaults: defaults)
        model.carbsQuantity = entered

        model.continueToBolus()

        #expect(model.alert == nil)
        #expect(model.bolusViewModel?.carbEntryChange?.quantity.doubleValue(for: .gram) == rounded)
        #expect(model.carbsQuantity == entered)
    }

    @Test
    func maximumAppliesBeforeRounding() throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let delegate = MockBolusEntryViewModelDelegate()
        let model = CarbEntryViewModel(delegate: delegate, userDefaults: defaults)
        model.carbsQuantity = 60.41

        model.continueToBolus()

        #expect(model.alert == .maximumExceeded)
        #expect(model.bolusViewModel == nil)
    }

    @Test
    func warningAppliesBeforeRounding() throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let delegate = MockBolusEntryViewModelDelegate()
        let model = CarbEntryViewModel(delegate: delegate, userDefaults: defaults)
        model.carbsQuantity = 30.11

        model.continueToBolus()

        #expect(model.alert == .confirmationRequired)
        #expect(model.bolusViewModel == nil)

        model.clearAlertAndContinueToBolus()

        #expect(model.bolusViewModel?.carbEntryChange?.quantity.doubleValue(for: .gram) == 30.1)
    }

    @Test
    func amountThatRoundsToZeroCannotContinue() throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let delegate = MockBolusEntryViewModelDelegate()
        let model = CarbEntryViewModel(delegate: delegate, userDefaults: defaults)
        model.carbsQuantity = 0.049

        model.continueToBolus()

        #expect(model.continueButtonDisabled)
        #expect(model.bolusViewModel == nil)
    }

    @Test(arguments: [(20.124, 20.124), (20.166, 20.2)])
    func editingRoundsOnlyChangedAmounts(entered: Double, saved: Double) throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let delegate = MockBolusEntryViewModelDelegate()
        let originalEntry = StoredCarbEntry.mock(20.124, at: Date())
        let model = CarbEntryViewModel(delegate: delegate, originalCarbEntry: originalEntry, userDefaults: defaults)
        model.foodType = "Lunch"
        model.carbsQuantity = entered

        model.continueToBolus()

        let change = try #require(model.bolusViewModel?.carbEntryChange)
        #expect(change.originalEntry == originalEntry)
        #expect(change.quantity.doubleValue(for: .gram) == saved)
    }

    @Test
    func changingAFavoriteFoodAmountRequiresConfirmation() throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let delegate = MockBolusEntryViewModelDelegate()
        let food = StoredFavoriteFood(
            name: "Lunch", carbsQuantity: LoopQuantity(unit: .gram, doubleValue: 30), foodType: "", absorptionTime: .hours(3)
        )
        defaults.favoriteFoods = [food]
        let originalEntry = StoredCarbEntry(
            startDate: Date(), quantity: food.carbsQuantity, foodType: food.foodType,
            absorptionTime: food.absorptionTime, favoriteFoodID: food.id
        )
        let model = CarbEntryViewModel(delegate: delegate, originalCarbEntry: originalEntry, userDefaults: defaults)
        model.carbsQuantity = 30.11

        model.continueToBolus()

        #expect(model.alert == .confirmationRequired)
        #expect(model.bolusViewModel == nil)
    }

    private func makeDefaults() throws -> UserDefaults {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.carbEntryLimits = try #require(CarbEntryLimits(warningGrams: 30.1, maximumGrams: 60.4))
        return defaults
    }
}

struct FavoriteFoodCarbAmountTests {
    @Test
    func favoriteFoodSaveRoundsTheEnteredAmount() {
        var savedFood: NewFavoriteFood?
        let model = FavoriteFoodAddEditViewModel(originalFavoriteFood: nil) { savedFood = $0 }
        model.name = "Lunch"
        model.foodType = "🌮"
        model.carbsQuantity = 0.051

        model.save()

        #expect(savedFood?.carbsQuantity.doubleValue(for: .gram) == 0.1)
    }

    @Test
    func editingFavoriteFoodNamePreservesTheStoredAmount() {
        let original = StoredFavoriteFood(
            name: "Lunch", carbsQuantity: LoopQuantity(unit: .gram, doubleValue: 0.049), foodType: "🌮", absorptionTime: .hours(3)
        )
        var savedFood: NewFavoriteFood?
        let model = FavoriteFoodAddEditViewModel(originalFavoriteFood: original) { savedFood = $0 }
        model.name = "Breakfast"

        model.save()

        #expect(savedFood?.name == "Breakfast")
        #expect(savedFood?.carbsQuantity == original.carbsQuantity)
    }
}

extension MockBolusEntryViewModelDelegate: CarbEntryViewModelDelegate {
    var defaultAbsorptionTimes: DefaultAbsorptionTimes { LoopCoreConstants.defaultCarbAbsorptionTimes }

    func isScheduleOverrideActive(at date: Date) -> Bool { false }

    func getGlucoseSamples(start: Date?, end: Date?) async throws -> [StoredGlucoseSample] { [] }

    func selectedFavoriteFoodLastEaten(_ favoriteFood: StoredFavoriteFood) async throws -> Date? { nil }

    func getFavoriteFoodCarbEntries(_ favoriteFood: StoredFavoriteFood) async throws -> [StoredCarbEntry] { [] }

    func getHistoricalChartsData(start: Date, end: Date) async throws -> HistoricalChartsData {
        throw BolusEntryViewTestError.responseUndefined
    }
}
