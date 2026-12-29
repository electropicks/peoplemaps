#!/usr/bin/env python3
"""Generate the tiny Xcode project using stdlib only; no XcodeGen installation."""
import pathlib, hashlib
root=pathlib.Path(__file__).resolve().parents[1]
project=root/'Peoplemaps.xcodeproj'; project.mkdir(exist_ok=True)
objects=[]
def ref(s): return hashlib.sha1(s.encode()).hexdigest()[:24].upper()
def obj(name,body):
    key=ref(name);objects.append(f'\t\t{key} = {{ {body} }};');return key
def files(folder):
    builds=[];resources=[]
    def group(directory):
        refs=[]
        for p in sorted(directory.glob('*')):
            if p.name=='Glyphs':  # the map's font, copied as a folder so the style finds Glyphs/<font>/<range>.pbf in the bundle
                key=obj(str(p.relative_to(root)),f'isa = PBXFileReference; lastKnownFileType = folder; path = {p.name}; sourceTree = "<group>";')
                refs.append(key);resources.append(obj('build:'+str(p.relative_to(root)),f'isa = PBXBuildFile; fileRef = {key};'));continue
            if p.is_dir() and p.suffix!='.xcassets':
                refs.append(group(p));continue
            if p.suffix not in {'.swift','.json','.md','.xcassets','.xcprivacy'}:continue
            kind={'swift':'sourcecode.swift','json':'text.json','md':'net.daringfireball.markdown','xcassets':'folder.assetcatalog','xcprivacy':'text.xml'}[p.suffix[1:]]
            key=obj(str(p.relative_to(root)),f'isa = PBXFileReference; lastKnownFileType = {kind}; path = "{p.name}"; sourceTree = "<group>";')
            build=obj('build:'+str(p.relative_to(root)),f'isa = PBXBuildFile; fileRef = {key};')
            refs.append(key);(builds if p.suffix=='.swift' else resources).append(build)
        return obj(str(directory.relative_to(root)),f'isa = PBXGroup; children = ({",".join(refs)}); path = {directory.name}; sourceTree = "<group>";')
    group(root/folder)
    return builds,resources
app_sources,app_resources=files('App'); test_sources,test_resources=files('UITests')
# The Share Extension (Share/): PeopleMaps in the share sheet. It only hands the shared link to the app, so it links nothing of ours.
share_sources,share_resources=files('Share')
# The region manifest ships in the app bundle, so the Map area section knows each region's release, files, sizes and checksums (Core/RegionManifest.swift).
regions_manifest=obj('Data/regions.json','isa = PBXFileReference; lastKnownFileType = text.json; path = "Data/regions.json"; sourceTree = "<group>";')
app_resources.append(obj('build:Data/regions.json',f'isa = PBXBuildFile; fileRef = {regions_manifest};'))
app_product=obj('app-product','isa = PBXFileReference; explicitFileType = wrapper.application; path = Peoplemaps.app; sourceTree = BUILT_PRODUCTS_DIR;')
test_product=obj('test-product','isa = PBXFileReference; explicitFileType = wrapper.cfbundle; path = PeoplemapsUITests.xctest; sourceTree = BUILT_PRODUCTS_DIR;')
share_product=obj('share-product','isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; path = PeoplemapsShare.appex; sourceTree = BUILT_PRODUCTS_DIR;')
obj('products',f'isa = PBXGroup; children = ({app_product},{test_product},{share_product}); name = Products; sourceTree = "<group>";')
obj('root',f'isa = PBXGroup; children = ({ref("App")},{ref("Share")},{ref("UITests")},{regions_manifest},{ref("products")}); sourceTree = "<group>";')
obj('core-package','isa = XCLocalSwiftPackageReference; relativePath = .;')
obj('map-package','isa = XCRemoteSwiftPackageReference; repositoryURL = "https://github.com/maplibre/maplibre-gl-native-distribution"; requirement = {kind = exactVersion; version = 6.31.0;};')
obj('ferrostar-package','isa = XCRemoteSwiftPackageReference; repositoryURL = "https://github.com/stadiamaps/ferrostar"; requirement = {kind = exactVersion; version = 0.59.0;};')
obj('core-product',f'isa = XCSwiftPackageProductDependency; package = {ref("core-package")}; productName = PeoplemapsCore;')
obj('map-product',f'isa = XCSwiftPackageProductDependency; package = {ref("map-package")}; productName = MapLibre;')
obj('ferrostar-product',f'isa = XCSwiftPackageProductDependency; package = {ref("ferrostar-package")}; productName = FerrostarCore;')
obj('ferrostar-link',f'isa = PBXBuildFile; productRef = {ref("ferrostar-product")};')
obj('core-link',f'isa = PBXBuildFile; productRef = {ref("core-product")};')
obj('map-link',f'isa = PBXBuildFile; productRef = {ref("map-product")};')
VERSION={'MARKETING_VERSION':'0.1.0','CURRENT_PROJECT_VERSION':'1'}
for name,sources,resources in [('app',app_sources,app_resources),('test',test_sources,test_resources),('share',share_sources,share_resources)]:
    obj(name+'-sources',f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(sources)}); runOnlyForDeploymentPostprocessing = 0;')
    obj(name+'-resources',f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(resources)}); runOnlyForDeploymentPostprocessing = 0;')
    frameworks=','.join([ref('core-link'),ref('map-link'),ref('ferrostar-link')]) if name=='app' else ''
    obj(name+'-frameworks',f'isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ({frameworks}); runOnlyForDeploymentPostprocessing = 0;')
    for config in ['Debug','Release']:
        settings={'SDKROOT':'iphoneos','IPHONEOS_DEPLOYMENT_TARGET':'27.0','SWIFT_VERSION':'6.0','TARGETED_DEVICE_FAMILY':'1',
                  'GENERATE_INFOPLIST_FILE':'YES','CODE_SIGN_STYLE':'Automatic','DEVELOPMENT_TEAM':'""','PRODUCT_NAME':'"$(TARGET_NAME)"',
                  'ENABLE_USER_SCRIPT_SANDBOXING':'NO','ONLY_ACTIVE_ARCH':'YES' if config=='Debug' else 'NO',
                  'SWIFT_OPTIMIZATION_LEVEL':'"-Onone"' if config=='Debug' else '"-O"',
                  'SWIFT_ACTIVE_COMPILATION_CONDITIONS':'"DEBUG $(inherited)"' if config=='Debug' else '"$(inherited)"',
                  'PRODUCT_BUNDLE_IDENTIFIER':{'app':'electrocorp.peoplemaps','test':'electrocorp.peoplemaps.uitests','share':'electrocorp.peoplemaps.share'}[name],
                  'LD_RUNPATH_SEARCH_PATHS':'"$(inherited) @executable_path/Frameworks"'}
        if name=='app':settings.update({'INFOPLIST_FILE':'App/Info.plist','CODE_SIGN_ENTITLEMENTS':'App/Peoplemaps.entitlements','INFOPLIST_KEY_UIApplicationSceneManifest_Generation':'YES','INFOPLIST_KEY_UISupportedInterfaceOrientations':'"UIInterfaceOrientationPortrait UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight"','INFOPLIST_KEY_CFBundleDisplayName':'Peoplemaps','INFOPLIST_KEY_ITSAppUsesNonExemptEncryption':'NO','INFOPLIST_KEY_NSLocationWhenInUseUsageDescription':'"PeopleMaps uses your location to start routes and time estimates from where you are, and while guiding you, also in the background, to show where you are and announce the next turn."','ASSETCATALOG_COMPILER_APPICON_NAME':'AppIcon','ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME':'AccentColor','PM_BUILD_COMMIT':'""',**VERSION})
        # An extension's version must match its app's.
        elif name=='share':settings.update({'INFOPLIST_FILE':'Share/Info.plist','INFOPLIST_KEY_CFBundleDisplayName':'PeopleMaps','SKIP_INSTALL':'YES','LD_RUNPATH_SEARCH_PATHS':'"$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks"',**VERSION})
        else:settings['TEST_TARGET_NAME']='Peoplemaps'
        obj(name+'-'+config,f'isa = XCBuildConfiguration; name = {config}; buildSettings = {{'+''.join(f'{k} = {v};' for k,v in settings.items())+'};')
    obj(name+'-config',f'isa = XCConfigurationList; buildConfigurations = ({ref(name+"-Debug")},{ref(name+"-Release")}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
# A fetched region (Scripts/fetch_data seattle-all) is copied into the app bundle root, where Core's Bundle.dataFile finds it before the fixture, which stays unused in the package's resource bundle. With none fetched the fixture is used.
REGION_SCRIPT=r'''region="$SRCROOT/Data/region/seattle-all/expected"
dest="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
files="seattle-graph.bin seattle-map.pmtiles seattle-search.sqlite.gz"
ok=1; for f in $files; do [ -f "$region/$f" ] || ok=0; done
if [ $ok = 1 ]; then for f in $files; do cp "$region/$f" "$dest/$f"; chmod 644 "$dest/$f"; done; echo "Bundled the fetched seattle-all region"
else echo "seattle-all not fetched (Scripts/fetch_data seattle-all): bundling the Seattle fixture"; fi
'''
obj('app-region','isa = PBXShellScriptBuildPhase; buildActionMask = 2147483647; files = (); inputPaths = (); name = "Bundle fetched region"; outputPaths = (); runOnlyForDeploymentPostprocessing = 0; shellPath = /bin/sh; shellScript = "'+REGION_SCRIPT.replace('\\','\\\\').replace('"','\\"').replace('\n','\\n')+'"; alwaysOutOfDate = 1;')
obj('proxy',f'isa = PBXContainerItemProxy; containerPortal = {ref("project")}; proxyType = 1; remoteGlobalIDString = {ref("app-target")}; remoteInfo = Peoplemaps;')
obj('test-dependency',f'isa = PBXTargetDependency; target = {ref("app-target")}; targetProxy = {ref("proxy")};')
obj('share-proxy',f'isa = PBXContainerItemProxy; containerPortal = {ref("project")}; proxyType = 1; remoteGlobalIDString = {ref("share-target")}; remoteInfo = PeoplemapsShare;')
obj('share-dependency',f'isa = PBXTargetDependency; target = {ref("share-target")}; targetProxy = {ref("share-proxy")};')
obj('share-embed-file',f'isa = PBXBuildFile; fileRef = {share_product}; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy,);}};')
obj('app-embed',f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; dstPath = ""; dstSubfolderSpec = 13; files = ({ref("share-embed-file")}); name = "Embed Foundation Extensions"; runOnlyForDeploymentPostprocessing = 0;')
for name,title,product,type_ in [('app','Peoplemaps',app_product,'com.apple.product-type.application'),('test','PeoplemapsUITests',test_product,'com.apple.product-type.bundle.ui-testing'),('share','PeoplemapsShare',share_product,'com.apple.product-type.app-extension')]:
    obj(name+'-target',f'isa = PBXNativeTarget; buildConfigurationList = {ref(name+"-config")}; buildPhases = ({ref(name+"-sources")},{ref(name+"-frameworks")},{ref(name+"-resources")}{","+ref("app-region")+","+ref("app-embed") if name=="app" else ""}); buildRules = (); dependencies = ({ {"test":ref("test-dependency"),"app":ref("share-dependency")}.get(name,"") }); name = {title}; productName = {title}; productReference = {product}; productType = "{type_}"; packageProductDependencies = ({",".join([ref("core-product"),ref("map-product"),ref("ferrostar-product")]) if name=="app" else ""});')
for config in ['Debug','Release']:
    obj('project-'+config,f'isa = XCBuildConfiguration; name = {config}; buildSettings = {{CLANG_ENABLE_MODULES = YES; CLANG_ENABLE_OBJC_ARC = YES; ALWAYS_SEARCH_USER_PATHS = NO;}};')
obj('project-config',f'isa = XCConfigurationList; buildConfigurations = ({ref("project-Debug")},{ref("project-Release")}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
obj('project',f'isa = PBXProject; attributes = {{LastUpgradeCheck = 2700; TargetAttributes = {{{ref("test-target")} = {{TestTargetID = {ref("app-target")};}};}};}}; buildConfigurationList = {ref("project-config")}; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en,Base); mainGroup = {ref("root")}; productRefGroup = {ref("products")}; projectDirPath = ""; projectRoot = ""; targets = ({ref("app-target")},{ref("test-target")},{ref("share-target")}); packageReferences = ({ref("core-package")},{ref("map-package")},{ref("ferrostar-package")});')
(project/'project.pbxproj').write_text('// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n'+'\n'.join(objects)+f'\n}}; rootObject = {ref("project")}; }}\n')
schemes=project/'xcshareddata/xcschemes';schemes.mkdir(parents=True,exist_ok=True)
def buildable(name,title):return f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ref(name+"-target")}" BuildableName="{title}{".app" if name=="app" else ".xctest"}" BlueprintName="{title}" ReferencedContainer="container:Peoplemaps.xcodeproj"/>'
(schemes/'Peoplemaps.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2700" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{buildable('app','Peoplemaps')}</BuildActionEntry></BuildActionEntries></BuildAction>
<TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"><Testables><TestableReference skipped="NO" parallelizable="NO">{buildable('test','PeoplemapsUITests')}</TestableReference></Testables></TestAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="NO"><BuildableProductRunnable runnableDebuggingMode="0">{buildable('app','Peoplemaps')}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES"><BuildableProductRunnable runnableDebuggingMode="0">{buildable('app','Peoplemaps')}</BuildableProductRunnable></ProfileAction>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>''')
print(project)
