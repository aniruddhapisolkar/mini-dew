import AppKit

/// An image's accent color as the command image cache keeps it (IconGlyph.swift's `ThemeAccentColor`, in AppKit).
public typealias ThemeAccentColor = NSColor

func makeThemeAccentColor(_ rgba: RGBA) -> ThemeAccentColor { NSColor(themeRGBA: rgba) }
