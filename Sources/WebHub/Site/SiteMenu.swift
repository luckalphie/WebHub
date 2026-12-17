import AppKit

extension SiteWindowController {
    func buildSiteMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: WebHubLanguage.format("About %@", appName), action: #selector(aboutSite), keyEquivalent: "")
        let updateItem = NSMenuItem(title: WebHubLanguage.text("Check for Updates…"), action: #selector(UpdateChecker.checkForUpdates(_:)), keyEquivalent: "")
        updateItem.target = UpdateChecker.shared
        appMenu.addItem(updateItem)
        appMenu.addItem(NSMenuItem.separator())
        let settingsItem = NSMenuItem(title: WebHubLanguage.text("Settings") + "…", action: #selector(LauncherAppDelegate.showSettings(_:)), keyEquivalent: ",")
        settingsItem.target = NSApp.delegate
        appMenu.addItem(settingsItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: WebHubLanguage.format("Hide %@", appName), action: #selector(hideSite), keyEquivalent: "h")
        appMenu.addItem(withTitle: WebHubLanguage.format("Quit %@", appName), action: #selector(closeSite), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        editItem.submenu = makeSiteEditMenu()
        mainMenu.addItem(editItem)

        let navItem = NSMenuItem()
        let navMenu = NSMenu(title: WebHubLanguage.text("Navigation"))
        navMenu.addItem(withTitle: WebHubLanguage.text("Back"), action: #selector(goBack), keyEquivalent: "[")
        navMenu.addItem(withTitle: WebHubLanguage.text("Forward"), action: #selector(goForward), keyEquivalent: "]")
        navMenu.addItem(withTitle: WebHubLanguage.text("Home"), action: #selector(goHome), keyEquivalent: "H")
        navMenu.addItem(withTitle: WebHubLanguage.text("Reload"), action: #selector(reload), keyEquivalent: "r")
        navMenu.addItem(withTitle: WebHubLanguage.text("Open Address"), action: #selector(focusAddress), keyEquivalent: "l")
        navMenu.addItem(NSMenuItem.separator())
        navMenu.addItem(withTitle: WebHubLanguage.text("New Tab"), action: #selector(newTab), keyEquivalent: "t")
        navMenu.addItem(withTitle: WebHubLanguage.text("Close Tab"), action: #selector(closeCurrentTab), keyEquivalent: "w")
        navItem.submenu = navMenu
        mainMenu.addItem(navItem)

        mainMenu.addItem(ViewMenu.makeItem())
        return mainMenu
    }

    func makeSiteEditMenu() -> NSMenu {
        let menu = NSMenu(title: WebHubLanguage.text("Edit"))
        menu.addItem(withTitle: WebHubLanguage.text("Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        menu.addItem(withTitle: WebHubLanguage.text("Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: WebHubLanguage.text("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        menu.addItem(withTitle: WebHubLanguage.text("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: WebHubLanguage.text("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let pastePlain = NSMenuItem(title: WebHubLanguage.text("Paste and Match Style"), action: #selector(NSTextView.pasteAsPlainText(_:)), keyEquivalent: "v")
        pastePlain.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(pastePlain)
        menu.addItem(withTitle: WebHubLanguage.text("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.addItem(.separator())
        let find = NSMenuItem(title: WebHubLanguage.text("Find in Page"), action: #selector(showFindBar), keyEquivalent: "f")
        find.target = self
        menu.addItem(find)
        let next = NSMenuItem(title: WebHubLanguage.text("Next Match"), action: #selector(findNext), keyEquivalent: "g")
        next.target = self
        menu.addItem(next)
        let previous = NSMenuItem(title: WebHubLanguage.text("Previous Match"), action: #selector(findPrevious), keyEquivalent: "G")
        previous.target = self
        menu.addItem(previous)
        return menu
    }
}
