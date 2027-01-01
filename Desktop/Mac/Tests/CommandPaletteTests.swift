//
//  CommandPaletteTests.swift
//  GhosttyTests
//
//  Tests for command palette query filtering and match ranking.
//

import Testing
import SwiftUI
@testable import Adeck

struct CommandPaletteFilterTests {
    private func option(
        title: String,
        subtitle: String? = nil,
        description: String? = nil,
        leadingColor: Color? = nil,
        sortKey: ObjectIdentifier? = nil
    ) -> CommandOption {
        CommandOption(
            title: title,
            subtitle: subtitle,
            description: description,
            leadingColor: leadingColor,
            sortKey: sortKey
        ) {}
    }

    /// Title matches outrank subtitle matches, which outrank description
    /// matches. Options that don't match at all are dropped.
    @Test func textMatchTiers() {
        let byDescription = option(title: "Alpha", description: "make it fast")
        let bySubtitle = option(title: "Beta", subtitle: "fast scrolling")
        let byTitle = option(title: "Fast Redraw")
        let noMatch = option(title: "Quit")

        let results = [noMatch, byDescription, bySubtitle, byTitle]
            .filteredAndSorted(query: "fast")

        #expect(results == [byTitle, bySubtitle, byDescription])
    }

    /// Options with equal scores keep their original relative order.
    @Test func tiesPreserveOriginalOrder() {
        let first = option(title: "New Window")
        let second = option(title: "New Tab")

        #expect([first, second].filteredAndSorted(query: "new") == [first, second])
        #expect([second, first].filteredAndSorted(query: "new") == [second, first])
    }

    /// Equal titles use their sort keys independent of input order.
    @Test func equalTitlesUseSortKey() {
        let firstKey = NSObject()
        let secondKey = NSObject()
        let first = option(
            title: "Focus: Shell",
            subtitle: "/tmp",
            sortKey: ObjectIdentifier(firstKey)
        )
        let second = option(
            title: "Focus: Shell",
            subtitle: "/tmp",
            sortKey: ObjectIdentifier(secondKey)
        )

        let forward = sortedTerminalPaletteOptions([first, second])
        let reverse = sortedTerminalPaletteOptions([second, first])
        #expect(forward == reverse)
    }

    @Test func searchAliasesMatchBilingualQueriesBelowTitleTier() {
        let aliasMatch = CommandOption(
            title: "向右分屏",
            description: "在右侧创建分屏",
            searchAliases: ["Split Right"]
        ) {}
        let titleMatch = CommandOption(
            title: "Split Left",
            description: "Split left"
        ) {}
        let descMatch = CommandOption(
            title: "Other",
            description: "split helper"
        ) {}

        let results = [descMatch, aliasMatch, titleMatch].filteredAndSorted(query: "split")
        #expect(results == [titleMatch, aliasMatch, descMatch])
    }

    @Test func terminalCommandPresentationFiltersEasterEggAndNoiseWhileKeepingCustomText() {
        #expect(TerminalCommandPresentation.shouldExcludeFromPalette(
            title: "Adeck",
            description: "Put a little Adeck in your terminal.",
            action: "text:👻",
            actionKey: "text"
        ))
        #expect(!TerminalCommandPresentation.shouldExcludeFromPalette(
            title: "Insert Signature",
            description: "Custom user snippet",
            action: "text:Regards",
            actionKey: "text"
        ))
        #expect(TerminalCommandPresentation.shouldExcludeFromPalette(
            title: "Paste from Selection",
            description: "Paste the contents of the selection clipboard.",
            action: "paste_from_selection",
            actionKey: "paste_from_selection"
        ))
        #expect(TerminalCommandPresentation.shouldExcludeFromPalette(
            title: "Copy Screen as HTML to Temporary File and Copy Path",
            description: "HTML export",
            action: "write_screen_file:copy,html",
            actionKey: "write_screen_file"
        ))
        #expect(!TerminalCommandPresentation.shouldExcludeFromPalette(
            title: "Copy Screen to Temporary File and Copy Path",
            description: "Plain export",
            action: "write_screen_file:copy",
            actionKey: "write_screen_file"
        ))
    }

    @Test func terminalCommandPresentationPreservesCustomEntries() {
        let custom = TerminalCommandPresentation.present(
            title: "Deploy Staging",
            description: "Run staging deploy script"
        )
        #expect(custom.title == "Deploy Staging")
        #expect(custom.description == "Run staging deploy script")
        #expect(custom.aliases.isEmpty)
    }
}
