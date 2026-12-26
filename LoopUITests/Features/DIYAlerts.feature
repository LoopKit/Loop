@DIYAlerts
Feature: DIY in-app alert presentation

@DIYALERT-TAPS
Scenario: The app takes taps after an in-app alert is acknowledged
    Given app is launched and intialy setup
    Then closed loop displays
    When I open CGM manager
      And I open CGM Simulator settings
      And I issue CGM Simulator alerts
        | Issue an immediate alert |
    Then alert "Alert: FG Title" displays within 10 seconds
    When I acknowledge alert "Alert: FG Title"
      And I close the CGM Simulator
    Then no alert displays
      And the app takes taps

@DIYALERT-TWO
Scenario: Two in-app alerts at the same time can both be acknowledged
    Given app is launched and intialy setup
    Then closed loop displays
    When I open CGM manager
      And I open CGM Simulator settings
      And I issue CGM Simulator alerts
        | seconds from now          |
        | seconds" critical alert   |
      And I close the CGM Simulator
      And I acknowledge these alerts within 150 seconds
        | Alert: FG Title          |
        | Critical Alert: FG Title |
    Then no alert displays
      And the app takes taps

@DIYALERT-RETRACT
Scenario: A glucose alert retracted by its source while showing goes away
    Given app is launched and intialy setup
    Then closed loop displays
    When I open CGM manager
      And I open CGM Simulator settings
      And I setup CGM Simulator
        | Model                | Constant |
        | Constant             | 180      |
        | GlucoseNoise         | 15       |
        | MeasurementFrequency | faster   |
    Then alert "High Glucose" displays within 180 seconds
      And alert "High Glucose" dismisses on its own within 180 seconds
