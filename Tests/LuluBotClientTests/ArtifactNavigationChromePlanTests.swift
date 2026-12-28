import Foundation
import LuluBotDesign
import Testing

@Suite("iOS Artifact 导航栏外观方案")
struct ArtifactNavigationChromePlanTests {
    private let lightPageTheme = ArtifactPageTheme(red: 1, green: 247.0 / 255.0, blue: 229.0 / 255.0, isDark: false)
    private let darkPageTheme = ArtifactPageTheme(red: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, isDark: true)

    @Test("无页面主题时跟随系统外观，不覆写也不回绑内容区")
    func followsSystemWhenPageThemeUnknown() {
        let lightSystem = ArtifactNavigationChromePlan.resolve(systemIsDark: false, pageTheme: nil)
        #expect(lightSystem.chromeIsDark == nil)
        #expect(lightSystem.pinsContentToSystemAppearance == false)

        let darkSystem = ArtifactNavigationChromePlan.resolve(systemIsDark: true, pageTheme: nil)
        #expect(darkSystem.chromeIsDark == nil)
        #expect(darkSystem.pinsContentToSystemAppearance == false)
    }

    @Test("网页明暗与系统一致时不覆写外观，保持原生继承链")
    func matchesSystemAppearance() {
        let matchedLight = ArtifactNavigationChromePlan.resolve(systemIsDark: false, pageTheme: lightPageTheme)
        #expect(matchedLight.chromeIsDark == nil)
        #expect(matchedLight.pinsContentToSystemAppearance == false)

        let matchedDark = ArtifactNavigationChromePlan.resolve(systemIsDark: true, pageTheme: darkPageTheme)
        #expect(matchedDark.chromeIsDark == nil)
        #expect(matchedDark.pinsContentToSystemAppearance == false)
    }

    @Test("网页明暗与系统相反时仅覆写导航栏外观，并把 WKWebView 回绑到真实系统外观")
    func overridesChromeAndPinsWebContent() {
        // 深色系统 + 固定浅色网页 -> 导航栏浅色玻璃，网页仍跟随系统深色
        let lightPageInDarkSystem = ArtifactNavigationChromePlan.resolve(systemIsDark: true, pageTheme: lightPageTheme)
        #expect(lightPageInDarkSystem.chromeIsDark == false)
        #expect(lightPageInDarkSystem.pinsContentToSystemAppearance == true)

        // 浅色系统 + 固定深色网页 -> 导航栏深色玻璃，网页仍跟随系统浅色
        let darkPageInLightSystem = ArtifactNavigationChromePlan.resolve(systemIsDark: false, pageTheme: darkPageTheme)
        #expect(darkPageInLightSystem.chromeIsDark == true)
        #expect(darkPageInLightSystem.pinsContentToSystemAppearance == true)
    }

    @Test("固定浅色米色背景解析为浅色网页")
    func parsesCreamBackgroundAsLight() {
        let theme = ArtifactPageTheme.parseCSSColor("rgb(255, 247, 229)")
        #expect(theme?.isDark == false)
        #expect(theme != nil)
    }
}
