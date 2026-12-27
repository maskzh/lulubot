import Foundation
import Testing
@testable import LuluBotCore

@Suite("Project 默认目录生成")
struct ProjectTests {
    @Test("中文与英文名称直接拼接到默认根路径")
    func defaultDirectoryBasic() {
        #expect(Project.defaultDirectoryRoot == "~/Documents/LuluBot")
        #expect(Project.defaultDirectory(forName: "我的项目") == "~/Documents/LuluBot/我的项目")
        #expect(Project.defaultDirectory(forName: "My Project") == "~/Documents/LuluBot/My Project")
    }

    @Test("首尾空白与多余连续空白被整理")
    func defaultDirectorySpaces() {
        #expect(Project.defaultDirectory(forName: "  My   Project  ") == "~/Documents/LuluBot/My Project")
        #expect(Project.defaultDirectory(forName: "\n 项目\t名称 \n") == "~/Documents/LuluBot/项目-名称")
    }

    @Test("斜杠、反斜杠、冒号、换行与控制字符替换为连字符并合并")
    func defaultDirectoryIllegalChars() {
        #expect(Project.defaultDirectory(forName: "a/b\\c:d") == "~/Documents/LuluBot/a-b-c-d")
        #expect(Project.defaultDirectory(forName: "a//b") == "~/Documents/LuluBot/a-b")
        #expect(Project.defaultDirectory(forName: "a\nb") == "~/Documents/LuluBot/a-b")
        #expect(Project.defaultDirectory(forName: "a\u{0}b") == "~/Documents/LuluBot/a-b")
    }

    @Test("路径穿越片段被去掉首尾点")
    func defaultDirectoryTraversal() {
        #expect(Project.defaultDirectory(forName: "..") == "")
        #expect(Project.defaultDirectory(forName: " . ") == "")
        #expect(Project.defaultDirectory(forName: "../evil") == "~/Documents/LuluBot/evil")
        #expect(Project.defaultDirectory(forName: ".hidden.") == "~/Documents/LuluBot/hidden")
    }

    @Test("纯空白或纯非法字符返回空字符串")
    func defaultDirectoryEmpty() {
        #expect(Project.defaultDirectory(forName: "") == "")
        #expect(Project.defaultDirectory(forName: "   \t\n ") == "")
        #expect(Project.defaultDirectory(forName: "///") == "")
        #expect(Project.defaultDirectory(forName: "\u{1}\u{2}") == "")
        #expect(Project.defaultDirectory(forName: " / : ") == "")
    }
}
