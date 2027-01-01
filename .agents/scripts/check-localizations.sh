#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
mac_root="$repo_root/Desktop/Mac"
catalog="$mac_root/Sources/Localizable.xcstrings"
adeck_l10n="$mac_root/AdeckKit/Sources/AdeckHUD/L10n.swift"
info_plist_strings="$mac_root/zh-Hans.lproj/InfoPlist.strings"
app_language_source="$mac_root/AdeckKit/Sources/AdeckHUD/AppLanguage.swift"
macos_main="$mac_root/Sources/App/main.swift"

fail() {
  printf 'localization check failed: %s\n' "$*" >&2
  exit 1
}

[ -f "$catalog" ] || fail "missing $catalog"
[ -f "$adeck_l10n" ] || fail "missing $adeck_l10n"
[ -f "$info_plist_strings" ] || fail "missing $info_plist_strings"
[ -f "$app_language_source" ] || fail "missing $app_language_source"

rg -q 'case english = "en"' "$app_language_source" ||
  fail "application language must support English"
rg -q 'case simplifiedChinese = "zh-Hans"' "$app_language_source" ||
  fail "application language must support Simplified Chinese"
rg -q 'default:[[:space:]]*$' "$app_language_source" ||
  fail "application language must default unsupported values to English"
rg -q 'UserDefaults\.standard\.set\(\[appLanguage\.rawValue\], forKey: "AppleLanguages"\)' "$macos_main" ||
  fail "macOS Bundle language must use the application language"
rg -q 'setenv\("ADECK_LANGUAGE", appLanguage\.rawValue, 1\)' "$macos_main" ||
  fail "core language must use the application language"
rg -q 'object_setClass\(Bundle\.main, AdeckLocalizedBundle\.self\)' "$macos_main" ||
  fail "Bundle localization must be locked to the application language"

ruby -rjson - "$catalog" <<'RUBY'
path = ARGV.fetch(0)
catalog = JSON.parse(File.read(path))
errors = []

placeholder_pattern = /%(?:\d+\$)?(?:lld|llu|ld|lu|zd|zu|[@dfius])|\$\{[^}]+\}/

catalog.fetch("strings").each do |key, entry|
  next if entry["extractionState"] == "stale"

  localizations = entry.fetch("localizations", {})
  chinese = localizations.dig("zh-Hans", "stringUnit", "value")
  errors << "#{key.inspect}: missing zh-Hans translation" if chinese.nil? || chinese.empty?

  if key.match?(/\p{Han}/)
    english = localizations.dig("en", "stringUnit", "value")
    errors << "#{key.inspect}: Chinese source key is missing an explicit English translation" if english.nil? || english.empty?
  end

  next if chinese.nil?

  source_placeholders = key.scan(placeholder_pattern).sort
  translated_placeholders = chinese.scan(placeholder_pattern).sort
  if source_placeholders != translated_placeholders
    errors << "#{key.inspect}: placeholder mismatch #{source_placeholders.inspect} != #{translated_placeholders.inspect}"
  end
end

unless errors.empty?
  warn errors.join("\n")
  exit 1
end
RUBY

ruby -rjson - "$catalog" "$mac_root/Sources" <<'RUBY'
catalog_path, source_root = ARGV
catalog = JSON.parse(File.read(catalog_path))
catalog_keys = catalog.fetch("strings").reject { |_, entry| entry["extractionState"] == "stale" }.keys.to_h { |key| [key, true] }
errors = []
call_pattern = /(?:String\(localized:|Text\(|Button\(|Label\(|Menu\(|Toggle\(|Picker\(|Section\(|GroupBox\(|NavigationLink\(|Link\(|\.help\(|\.accessibilityLabel\(|\.accessibilityHint\()\s*"((?:\\.|[^"])*)"/

Dir.glob(File.join(source_root, "**", "*.swift")).sort.each do |path|
  File.foreach(path).with_index(1) do |line, line_number|
    line.scan(call_pattern).flatten.each do |literal|
      next if literal.empty?
      next if literal.include?("\\(")
      next if line.include?('"""')

      key = literal
        .gsub('\\"', '"')
        .gsub("\\n", "\n")
        .gsub("\\t", "\t")
        .gsub("\\\\", "\\")
      next if catalog_keys[key]

      errors << "#{path}:#{line_number}: #{key.inspect} is missing from Localizable.xcstrings"
    end
  end
end

unless errors.empty?
  warn errors.join("\n")
  exit 1
end
RUBY

ruby -rjson -rrexml/document - "$catalog" "$mac_root/Sources/App/MainMenu.xib" <<'RUBY'
catalog_path, xib_path = ARGV
catalog = JSON.parse(File.read(catalog_path))
document = REXML::Document.new(File.read(xib_path))
errors = []

REXML::XPath.each(document, "//*[@title]") do |element|
  title = element.attributes["title"]
  next if title.nil? || title.empty?

  entry = catalog.dig("strings", title)
  chinese = entry&.dig("localizations", "zh-Hans", "stringUnit", "value")
  errors << "#{xib_path}: #{title.inspect} is missing zh-Hans in Localizable.xcstrings" if chinese.nil? || chinese.empty?
end

unless errors.empty?
  warn errors.uniq.join("\n")
  exit 1
end
RUBY

adeck_ui_literals="$(
  rg -n --glob '*.swift' \
    '(Text|Button|Label|Menu|Toggle|Picker|Section|GroupBox|NavigationLink|Link)\(\s*"[A-Za-z][^"\\]*(?:\\.[^"\\]*)*"|\.(help|accessibilityLabel|accessibilityHint)\(\s*"[A-Za-z][^"\\]*(?:\\.[^"\\]*)*"' \
    "$mac_root/AdeckKit/Sources/AdeckHUD" \
    | grep -vE 'L10n\.swift|DebugHarness\.swift|Text\("(z|English|Deutsch|Türkçe|Claude|Codex/Gemini|Cursor|Copilot|AdeckHUD|my-project)"|aboutLink\("(GitHub|Issues)"' \
    || true
)"

if [ -n "$adeck_ui_literals" ]; then
  printf '%s\n' "$adeck_ui_literals" >&2
  fail "AdeckHUD user-visible literals must use L10n"
fi

ruby - "$info_plist_strings" <<'RUBY'
path = ARGV.fetch(0)
source = File.read(path)
required_keys = %w[
  CFBundleDisplayName
  CFBundleName
  NSAppleEventsUsageDescription
  NSBluetoothAlwaysUsageDescription
  NSCameraUsageDescription
  NSContactsUsageDescription
  NSLocalNetworkUsageDescription
  NSLocationTemporaryUsageDescriptionDictionary
  NSLocationUsageDescription
  NSMicrophoneUsageDescription
  NSMotionUsageDescription
  NSPhotoLibraryUsageDescription
  NSRemindersUsageDescription
  NSSpeechRecognitionUsageDescription
  NSSystemAdministrationUsageDescription
]
entries = source.scan(/^"([^"]+)"\s*=\s*"((?:\.|[^"])*)";$/).to_h
missing = required_keys.reject { |key| entries[key] && !entries[key].empty? }
unless missing.empty?
  warn missing.map { |key| "Info.plist key #{key.inspect} is missing zh-Hans" }.join("\n")
  exit 1
end
RUBY

ruby - "$adeck_l10n" <<'RUBY'
path = ARGV.fetch(0)
source = File.read(path)
errors = []
tables = {}

%w[en zh].each do |language|
  body = source[/private static let #{language}: \[String: String\] = \[(.*?)\n    \]/m, 1]
  unless body
    errors << "missing AdeckHUD #{language} dictionary"
    next
  end

  entries = body.scan(/^\s*"([^"]+)"\s*:\s*"((?:\\.|[^"])*)",?\s*$/)
  tables[language] = entries.to_h
  counts = Hash.new(0)
  entries.each { |key, _| counts[key] += 1 }
  duplicates = counts.select { |_, count| count > 1 }.keys
  errors.concat(duplicates.map { |key| "duplicate AdeckHUD #{language} key #{key.inspect}" })
end

if tables.keys.sort == %w[en zh]
  english_only = tables["en"].keys - tables["zh"].keys
  chinese_only = tables["zh"].keys - tables["en"].keys
  errors.concat(english_only.map { |key| "AdeckHUD key #{key.inspect} is missing zh" })
  errors.concat(chinese_only.map { |key| "AdeckHUD key #{key.inspect} is missing en" })

  placeholder_pattern = /%(?:\d+\$)?(?:lld|llu|ld|lu|zd|zu|[@dfius])/
  (tables["en"].keys & tables["zh"].keys).each do |key|
    english_placeholders = tables["en"][key].scan(placeholder_pattern).sort
    chinese_placeholders = tables["zh"][key].scan(placeholder_pattern).sort
    if english_placeholders != chinese_placeholders
      errors << "AdeckHUD key #{key.inspect} has mismatched placeholders"
    end
  end
end

unless errors.empty?
  warn errors.join("\n")
  exit 1
end
RUBY

appkit_literals="$(
  rg -n --glob '*.swift' \
    '(messageText|informativeText|toolTip|placeholderString|window\.title)\s*=\s*"|NSMenuItem\(title:\s*"|addButton\(withTitle:\s*"' \
    "$mac_root/Sources" "$mac_root/AdeckKit/Sources/AdeckHUD" \
    | grep -vE '=\s*""|=\s*"👻"' \
    || true
)"

if [ -n "$appkit_literals" ]; then
  printf '%s\n' "$appkit_literals" >&2
  fail "AppKit user-visible literals must use String(localized:) or AdeckHUD L10n"
fi

ios_catalog="$repo_root/Mobile/iOS/AdeckMobile/Resources/Localizable.xcstrings"
ruby -rjson - "$catalog" "$adeck_l10n" "$ios_catalog" <<'RUBY'
mac_path, adeck_path, ios_path = ARGV
errors = []

forbidden_terms = [
  "成绩单",
  "方向盘",
  "端子种类",
  "停止这个转弯",
  "底层转录文件",
  "工作智能体",
  "超级智能体",
  "子智能体",
  "\u200B",
]

check_zh = lambda do |source, key, value|
  return if value.nil? || value.empty?

  forbidden_terms.each do |term|
    if value.include?(term)
      errors << "#{source}: #{key.inspect} contains forbidden translation/character #{term.inspect} in #{value.inspect}"
    end
  end
end

# Check macOS Localizable.xcstrings
mac_catalog = JSON.parse(File.read(mac_path))
mac_catalog.fetch("strings").each do |key, entry|
  next if entry["extractionState"] == "stale"

  zh = entry.dig("localizations", "zh-Hans", "stringUnit", "value")
  check_zh.call("macOS", key, zh)
end

# Check AdeckHUD L10n.swift zh dictionary
ci_source = File.read(adeck_path)
ci_zh_body = ci_source[/private static let zh: \[String: String\] = \[(.*?)\n    \]/m, 1]
if ci_zh_body
  ci_zh_body.scan(/^\s*"([^"]+)"\s*:\s*"((?:\\.|[^"])*)",?\s*$/).each do |key, value|
    check_zh.call("AdeckHUD", key, value)
  end
end

# Check iOS Localizable.xcstrings (placeholders + forbidden terms)
if File.file?(ios_path)
  ios_catalog = JSON.parse(File.read(ios_path))
  placeholder_pattern = /%(?:\d+\$)?(?:lld|llu|ld|lu|zd|zu|[@dfius]|(?:\.\d+)?f)|\$\{[^}]+\}/
  ios_catalog.fetch("strings").each do |key, entry|
    zh = entry.dig("localizations", "zh-Hans", "stringUnit", "value")
    next if zh.nil? || zh.empty?

    check_zh.call("iOS", key, zh)
    source_placeholders = key.scan(placeholder_pattern).sort
    translated_placeholders = zh.scan(placeholder_pattern).sort
    if source_placeholders != translated_placeholders
      errors << "iOS: #{key.inspect}: placeholder mismatch #{source_placeholders.inspect} != #{translated_placeholders.inspect}"
    end
  end
end

unless errors.empty?
  warn errors.join("\n")
  exit 1
end
RUBY

printf 'Localization check passed: English and Simplified Chinese are complete.\n'
