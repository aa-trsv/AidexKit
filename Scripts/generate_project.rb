#!/usr/bin/env ruby
# Regenerates AidexKit.xcodeproj from source layout (same shape as OttaiKit).
# Run from the repo root: ruby AidexKit/Scripts/generate_project.rb

require 'xcodeproj'
require 'fileutils'

REPO_ROOT = File.expand_path('..', __dir__)
PROJECT_PATH = File.join(REPO_ROOT, 'AidexKit.xcodeproj')

FileUtils.rm_rf(PROJECT_PATH)
proj = Xcodeproj::Project.new(PROJECT_PATH)

# ---------------------------------------------------------------------------
# Project-level build settings (same as OttaiKit: gem defaults + iOS 17)
# ---------------------------------------------------------------------------
proj.build_configurations.each do |cfg|
  cfg.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '17.0'
  cfg.build_settings['SWIFT_VERSION'] = '5.0'
  cfg.build_settings['PRODUCT_NAME'] = '$(TARGET_NAME)'
  if cfg.name == 'Debug'
    cfg.build_settings['ONLY_ACTIVE_ARCH'] = 'YES'
  else
    cfg.build_settings['VALIDATE_PRODUCT'] = 'YES'
  end
end

# ---------------------------------------------------------------------------
# File references for frameworks resolved via the workspace build products
# ---------------------------------------------------------------------------
frameworks_group = proj.frameworks_group

def framework_ref(group, name, source_tree: 'BUILT_PRODUCTS_DIR', path: nil)
  ref = group.new_reference(path || name)
  ref.source_tree = source_tree
  ref.last_known_file_type = 'wrapper.framework'
  ref.include_in_index = '0'
  ref
end

loopkitui_ref = framework_ref(frameworks_group, 'LoopKitUI.framework')
foundation_ref = proj.new(Xcodeproj::Project::Object::PBXFileReference)
foundation_ref.name = 'Foundation.framework'
foundation_ref.path = 'Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/System/Library/Frameworks/Foundation.framework'
foundation_ref.source_tree = 'DEVELOPER_DIR'
foundation_ref.last_known_file_type = 'wrapper.framework'
frameworks_group << foundation_ref

# ---------------------------------------------------------------------------
# Helper: add a framework-style target with all Swift sources under a folder
# ---------------------------------------------------------------------------
def add_target(proj, name, sources_dir, settings, linked_refs)
  target = proj.new_target(:framework, name, :ios, '17.0')
  target.build_configurations.each do |cfg|
    cfg.build_settings.merge!({
      'PRODUCT_NAME' => '$(TARGET_NAME:c99extidentifier)',
      'PRODUCT_BUNDLE_IDENTIFIER' => "ru.artpancreas.#{name}",
      'CODE_SIGN_STYLE' => 'Automatic',
      'CLANG_ENABLE_OBJC_WEAK' => 'NO',
      'CURRENT_PROJECT_VERSION' => '1',
      'MARKETING_VERSION' => '1.0',
      'SUPPORTED_PLATFORMS' => 'iphoneos iphonesimulator',
      'TARGETED_DEVICE_FAMILY' => '1',
      'LD_RUNPATH_SEARCH_PATHS' => ['$(inherited)', '@executable_path/Frameworks', '@loader_path/Frameworks'],
      'SWIFT_EMIT_LOC_STRINGS' => 'YES',
    })
    cfg.build_settings.merge!(settings) if settings
    cfg.build_settings['VALIDATE_PRODUCT'] = 'YES' if cfg.name == 'Release'
  end

  group = proj.new_group(name, sources_dir)
  Dir.glob(File.join(File.expand_path(sources_dir, REPO_ROOT), '**', '*.swift')).sort.each do |path|
    rel = path.sub(File.expand_path(sources_dir, REPO_ROOT) + '/', '')
    parent = group
    rel.split('/')[0..-2].each do |segment|
      existing = parent.groups.find { |g| g.name == segment }
      parent = existing || parent.new_group(segment, segment)
    end
    file_ref = parent.new_reference(File.basename(path))
    target.add_file_references([file_ref])
  end

  linked_refs.each { |ref| target.frameworks_build_phase.add_file_reference(ref) }
  target
end

framework_settings = {
  'DEFINES_MODULE' => 'YES',
  'DYLIB_COMPATIBILITY_VERSION' => '1',
  'DYLIB_CURRENT_VERSION' => '1',
  'DYLIB_INSTALL_NAME_BASE' => '@rpath',
  'GENERATE_INFOPLIST_FILE' => 'YES',
  'INSTALL_PATH' => '$(LOCAL_LIBRARY_DIR)/Frameworks',
  'SKIP_INSTALL' => 'YES',
  'VERSIONING_SYSTEM' => 'apple-generic',
  'VERSION_INFO_PREFIX' => '',
}

# ---------------------------------------------------------------------------
# Target: AidexKit (core framework — driver + CGMManager)
# ---------------------------------------------------------------------------
aidexkit = add_target(proj, 'AidexKit', 'AidexKit', framework_settings, [foundation_ref, loopkitui_ref])

# ---------------------------------------------------------------------------
# Target: AidexKitUI (UI framework — depends on AidexKit, LoopKitUI)
# ---------------------------------------------------------------------------
aidexkit_ui = add_target(proj, 'AidexKitUI', 'AidexKitUI', framework_settings,
                         [foundation_ref, aidexkit.product_reference, loopkitui_ref])
aidexkit_ui.add_dependency(aidexkit)

# ---------------------------------------------------------------------------
# Target: AidexPlugin (.loopplugin bundle)
# ---------------------------------------------------------------------------
plugin_settings = framework_settings.merge(
  'WRAPPER_EXTENSION' => 'loopplugin',
  'DEFINES_MODULE' => 'NO',
  'INFOPLIST_FILE' => 'AidexPlugin/Info.plist',
  'GENERATE_INFOPLIST_FILE' => 'NO',
)
plugin = add_target(proj, 'AidexPlugin', 'AidexPlugin', plugin_settings,
                    [foundation_ref, aidexkit.product_reference, aidexkit_ui.product_reference, loopkitui_ref])
plugin.add_dependency(aidexkit)
plugin.add_dependency(aidexkit_ui)

# copy-plugins.sh expects the plugin bundle's own Frameworks/ subdir to contain
# the dependent frameworks; it copies them out into FreeAPS.app/Frameworks at
# install time. Without this Embed phase, dyld can't resolve
# @rpath/AidexKit.framework when FreeAPS calls Bundle.loadAndReturnError().
embed = plugin.new_copy_files_build_phase('Embed Frameworks')
embed.dst_subfolder_spec = '10' # Frameworks
[aidexkit.product_reference, aidexkit_ui.product_reference].each do |fw_ref|
  bf = embed.add_file_reference(fw_ref)
  bf.settings = { 'ATTRIBUTES' => ['CodeSignOnCopy', 'RemoveHeadersOnCopy'] }
end

plugin_group = proj.main_group.find_subpath('AidexPlugin', false)
if plugin_group
  info_ref = plugin_group.new_reference('Info.plist')
  info_ref.last_known_file_type = 'text.plist.xml'
end

# ---------------------------------------------------------------------------
# Target: AidexKitTests (XCTest bundle for the AidexKit framework)
# ---------------------------------------------------------------------------
tests = proj.new_target(:unit_test_bundle, 'AidexKitTests', :ios, '17.0')
tests.build_configurations.each do |cfg|
  cfg.build_settings.merge!({
    'PRODUCT_NAME' => '$(TARGET_NAME)',
    'PRODUCT_BUNDLE_IDENTIFIER' => 'ru.artpancreas.AidexKitTests',
    'CODE_SIGN_STYLE' => 'Automatic',
    'CLANG_ENABLE_OBJC_WEAK' => 'NO',
    'CURRENT_PROJECT_VERSION' => '1',
    'MARKETING_VERSION' => '1.0',
    'SUPPORTED_PLATFORMS' => 'iphoneos iphonesimulator',
    'TARGETED_DEVICE_FAMILY' => '1',
    'SWIFT_EMIT_LOC_STRINGS' => 'NO',
    'SWIFT_VERSION' => '5.0',
    'GENERATE_INFOPLIST_FILE' => 'YES',
    'LD_RUNPATH_SEARCH_PATHS' => ['$(inherited)', '@executable_path/Frameworks', '@loader_path/Frameworks'],
  })
end

tests_group = proj.new_group('AidexKitTests', 'AidexKitTests')
Dir.glob(File.join(REPO_ROOT, 'AidexKitTests', '*.swift')).sort.each do |path|
  ref = tests_group.new_reference(File.basename(path))
  tests.add_file_references([ref])
end
tests.add_dependency(aidexkit)
tests.frameworks_build_phase.add_file_reference(foundation_ref)
tests.frameworks_build_phase.add_file_reference(aidexkit.product_reference)

# ---------------------------------------------------------------------------
# Shared scheme: builds all targets, runs AidexKitTests
# ---------------------------------------------------------------------------
proj.save

scheme = Xcodeproj::XCScheme.new
scheme.add_build_target(aidexkit)
scheme.add_build_target(aidexkit_ui)
scheme.add_build_target(plugin)
scheme.add_test_target(tests)
scheme.test_action.code_coverage_enabled = true
scheme.save_as(PROJECT_PATH, 'AidexKit', true)

puts "Wrote #{PROJECT_PATH}"
