#!/usr/bin/env python3
"""Checks a built zContainer app (Payload/LiveContainer.app, or an .ipa holding
one) without Apple tools. build.sh runs it on every build; run it by hand on an
IPA with the same settings the build used, e.g.

    ZC_BUNDLE_ID=com.example.app ZC_EXTENSIONS=0 Scripts/zc/check.py build/zc/X.ipa

What it checks:
- layout: the frameworks, extensions and resources that should be in the bundle
  (and none of the extensions when ZC_EXTENSIONS=0), no headers left in it, and
  nothing of SideStore or AltStore in it (file names, Info.plists, entitlements);
- every Mach-O we build is arm64 iOS with minos ZC_MIN_IOS and sdk
  ZC_RECORDED_SDK (the prebuilt OpenSSL and CydiaSubstrate are listed but not
  judged);
- every @rpath dependency is embedded, the main executable loads only libSystem,
  LiveContainerShared and LiveProcess don't load UIKit, every extension starts in
  NSExtensionMain, and the symbols looked up by name at run time are exported
  (LiveContainerMain, the SwiftUI app's main, ZSigner);
- signing (--signing, from ZC_ADHOC_SIGN): "adhoc", the build's own signatures:
  everything Xcode signs is signed, TestJITLess.dylib isn't, and the app and its
  extensions carry their targets' entitlements; "none", an unsigned build;
  "other", a copy re-signed by another tool, where every binary must be signed;
- every Info.plist parses and has the keys iOS needs, with no $(...) left, the
  bundle IDs expected for this variant, the SDK the binaries record, and
  LiveProcess's permission strings; *Dictionary keys the build adds hold
  dictionaries; the main Info.plist carries the ZeusCompanion marker Zeus looks
  for before it hands over its certificate, and allows local networking, which
  Zeus's install links to http://127.0.0.1 need;
- LaunchAppExtension's Metadata.appintents parses;
- the compiled string tables parse, every language has every key, and none of
  them mentions SideStore or AltStore;
- the license texts the About page shows (LCLicense.swift) are in Licenses/;
- zContainer's identity: the build's URL scheme (ZC_URL_SCHEME, zcontainer by
  default) comes first and no livecontainer scheme is declared or queried, the
  queried schemes are only that one and zeus, the name is zContainer (the share
  extension's too, which the share sheet shows), the keychain groups are
  <team>.app.reiko.zcontainer.shared and .1 to .127 and the app group is
  group.app.reiko.zeus, the one zContainer shares with Zeus (installers add the
  team), and no user-facing string (string tables, InfoPlist.strings,
  Info.plist values, the Shortcuts action) says LiveContainer, except the About
  page's credits (lc.about.*) and links to LiveContainer's own pages.

verify_sig.py checks the signatures themselves.
"""
import argparse
import json
import os
import plistlib
import re
import shutil
import struct
import sys
import tempfile
import zipfile
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.dont_write_bytecode = True  # keep __pycache__ out of the source tree
sys.path.insert(0, HERE)
import codesign  # noqa: E402
import macho  # noqa: E402
import pbxproj  # noqa: E402

PREBUILT = ('Frameworks/OpenSSL.framework/', 'Frameworks/CydiaSubstrate.framework/',
            'Frameworks/SideStoreApp.framework/',
            # The bundled original translator module: a seed
            # payload the host copies into Tweaks on first
            # launch, and the bootstrap's fallback when the
            # seeded copy is refused (2.0.0.21).
            'Frameworks/SideStoreTranslator.dylib',
            # The built-in JIT module seed: built here but at
            # StikJIT's iOS 17.4 floor, with its @rpath
            # dependency resolved inside the module; its
            # signature is still checked like the others.
            'Frameworks/ZCJIT.framework/')
SIDESTORE_FILES = [
    'Frameworks/SideStoreApp.framework/SideStore',
    'Frameworks/SideStoreSupport.framework/SideStoreSupport',
    'Metadata.appintents/extract.actionsdata',
    'Metadata.appintents/version.json',
]
ALWAYS = [
    'LiveContainer', 'Info.plist', 'PkgInfo', 'Settings.bundle/Root.plist', 'universal.js',
    'ZCAppIcon.png', 'ZCAppIcon60x60@2x.png', 'ZCAppIcon60x60@3x.png', 'ZCAppIcon76x76@2x~ipad.png',
    'ZCAppIcon83.5x83.5@2x~ipad.png',
    'en.lproj/Localizable.strings', 'en.lproj/Localizable.stringsdict', 'en.lproj/InfoPlist.strings',
    'Frameworks/LiveContainerShared.framework/LiveContainerShared',
    'Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI',
    'Frameworks/OpenSSL.framework/OpenSSL', 'Frameworks/CydiaSubstrate.framework/CydiaSubstrate',
    'Frameworks/TweakLoader.dylib', 'Frameworks/TestJITLess.dylib', 'Frameworks/ZSign.dylib',
    'Frameworks/ZCJIT.framework/ZCJIT', 'Frameworks/ZCJIT.framework/Info.plist',
    'Frameworks/ZCJIT.framework/Frameworks/StikJIT.framework/StikJIT',
    'Frameworks/ZCJIT.framework/Frameworks/StikJIT.framework/universal.js',
    'ZCJIT.framework.module.json',
    # The ZCDroid placeholder guest (2.0.0.24): built here
    # like the rest, seeded hidden by the host.
    'ZCDroidStub.app/ZCDroidStub', 'ZCDroidStub.app/Info.plist',
    'ZCDroidStub.app/AppIcon60x60@3x.png',
]
EXTENSIONS = [
    'PlugIns/LiveProcess.appex/LiveProcess',
    'PlugIns/ShareExtension.appex/ShareExtension',
    'PlugIns/LaunchAppExtension.appex/LaunchAppExtension',
    'PlugIns/LaunchAppExtension.appex/Metadata.appintents/extract.actionsdata',
    'PlugIns/LaunchAppExtension.appex/Metadata.appintents/version.json',
]
# Libraries a binary may load at launch. UIKit has to wait until LCBootstrap has
# set up the guest app, and LiveProcess keeps it from loading at all.
ONLY_LINKS = {'LiveContainer': ['/usr/lib/libSystem.B.dylib']}
UIKIT = '/System/Library/Frameworks/UIKit.framework/UIKit'
NO_UIKIT = ['Frameworks/LiveContainerShared.framework/LiveContainerShared', 'PlugIns/LiveProcess.appex/LiveProcess']
EXPORTS = {
    'Frameworks/LiveContainerShared.framework/LiveContainerShared': ['_LiveContainerMain'],
    'Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI': ['_main'],
    'Frameworks/ZSign.dylib': ['_OBJC_CLASS_$_ZSigner'],
}
# What Zeus checks in the main Info.plist before it puts its certificate in the
# app (ZContainer.isMarked in Zeus); LCZeusCertificate reads that file.
ZEUS_COMPANION = {'Kind': 'zContainer', 'Protocol': 1}
STORES = re.compile(r'(?i)side-?store|alt-?store')
# The About page's license texts: LCLicense.swift names each file, which the
# build copies into Licenses/.
LICENSE_LIST = 'LiveContainerSwiftUI/Views/Settings/About/LCLicense.swift'
LICENSE_FILE = re.compile(r'fileName:\s*"([^"]+)"')
# zContainer's identity. The keychain groups don't follow the bundle ID: they are
# the same for every build, as LiveContainer's are, so a test build under another
# App ID still finds them. Neither does the app group, the one shared with Zeus:
# the entitlements ask for the base name and the installer adds the team. The URL
# scheme is ZC_URL_SCHEME (--url-scheme), and the app queries it (canOpenURL on
# itself) and Zeus's.
# The built-in shortcuts query their apps' schemes (WeChat,
# AltStore Classic, Muse) so they can tell installed from not.
OTHER_QUERIED_SCHEMES = ['zeus', 'weixin', 'altstore-classic', 'hatch']
NAME = 'zContainer'
KEYCHAIN_GROUP = 'app.reiko.zcontainer.shared'
KEYCHAIN_GROUP_COUNT = 128
APP_GROUPS = ['group.app.reiko.zeus', 'group.com.SideStore.SideStore', 'group.com.rileytestut.AltStore']
# The old name, outside URLs and links to LiveContainer's own pages, which may
# keep it (a link to LiveContainer's FAQ is still called that).
OLD_NAME = re.compile(r'(?i)live\s?container')
UPSTREAM_LINK = re.compile(r'\[[^\]]*\]\s*\(https?://(?:github\.com/(?:LiveContainer|khanhduytran0)/LiveContainer|'
                           r'livecontainer\.github\.io)[^)\s]*\)')
URL = re.compile(r'[a-z][a-z0-9+.-]*://[^\s)\]"]+', re.I)
CREDIT_KEYS = 'lc.about.'  # Settings > About zContainer credits LiveContainer by name
REQUIRED_KEYS = ['CFBundleIdentifier', 'CFBundleExecutable', 'CFBundlePackageType', 'CFBundleInfoDictionaryVersion',
                 'CFBundleShortVersionString', 'CFBundleVersion', 'CFBundleSupportedPlatforms', 'MinimumOSVersion',
                 'UIDeviceFamily']


# Info.plist keys people see: the Home Screen name, and the name iOS falls back
# to and says. Usage descriptions are checked too.
VISIBLE_KEYS = ('CFBundleDisplayName', 'CFBundleName', 'CFBundleSpokenName')


def says_old_name(value):
    """Whether a user-facing value (a string, or a plural dictionary) still says
    LiveContainer, leaving out URLs and links to LiveContainer's own pages."""
    return any(OLD_NAME.search(URL.sub('', UPSTREAM_LINK.sub('', text))) for text in strings_in(value))


def strings_in(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for v in value.values():
            yield from strings_in(v)
    elif isinstance(value, list):
        for v in value:
            yield from strings_in(v)


# zContainer's icon is its original upstream artwork, restored byte-for-byte
# in 2.0.0.4 (baseline commit d0804ad, AppIcon.appiconset/AppIcon1024.png):
# the pink grid on its pink gradient ground. The loose ZCAppIcon.png is that
# file resized 1024 -> 1024, so these sampled pixels must match it (the
# 2.0.0.3 re-render had a white corner (255, 255, 255) and must not return).
ICON_PIXELS = {(0, 0): (230, 75, 174), (1023, 0): (197, 48, 143),
               (512, 512): (196, 48, 142), (256, 256): (253, 246, 250)}


def png_pixels(path, points):
    """{(x, y): (r, g, b)} sampled from a non-interlaced 8/16-bit PNG."""
    with open(path, 'rb') as f:
        data = f.read()
    if data[:8] != b'\x89PNG\r\n\x1a\n':
        raise ValueError('not a PNG')
    pos, idat, plte, ihdr = 8, b'', None, None
    while pos < len(data):
        length, kind = struct.unpack('>I4s', data[pos:pos + 8])
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b'IHDR':
            ihdr = struct.unpack('>IIBBBBB', chunk)
        elif kind == b'PLTE':
            plte = chunk
        elif kind == b'IDAT':
            idat += chunk
        elif kind == b'IEND':
            break
    width, height, depth, color_type, _, _, interlace = ihdr
    if interlace:
        raise ValueError('interlaced PNG')
    channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[color_type]
    step = depth // 8
    bpp = channels * step
    stride = width * bpp
    raw = zlib.decompress(idat)
    wanted = {}
    for x, y in points:
        wanted.setdefault(y, []).append(x)
    sampled = {}
    previous = bytearray(stride)
    offset = 0
    for y in range(height):
        filter_type = raw[offset]
        line = bytearray(raw[offset + 1:offset + 1 + stride])
        offset += 1 + stride
        if filter_type == 1:
            for i in range(bpp, stride):
                line[i] = (line[i] + line[i - bpp]) & 0xff
        elif filter_type == 2:
            for i in range(stride):
                line[i] = (line[i] + previous[i]) & 0xff
        elif filter_type == 3:
            for i in range(stride):
                left = line[i - bpp] if i >= bpp else 0
                line[i] = (line[i] + ((left + previous[i]) >> 1)) & 0xff
        elif filter_type == 4:
            for i in range(stride):
                left = line[i - bpp] if i >= bpp else 0
                up = previous[i]
                up_left = previous[i - bpp] if i >= bpp else 0
                estimate = left + up - up_left
                distances = (abs(estimate - left), abs(estimate - up), abs(estimate - up_left))
                predictor = left if distances[0] <= distances[1] and distances[0] <= distances[2] \
                    else (up if distances[1] <= distances[2] else up_left)
                line[i] = (line[i] + predictor) & 0xff
        previous = line
        for x in wanted.get(y, []):
            i = x * bpp
            if color_type == 3:
                j = line[i] * 3
                sampled[(x, y)] = tuple(plte[j:j + 3])
            elif color_type == 0:
                sampled[(x, y)] = (line[i], line[i], line[i])
            else:
                sampled[(x, y)] = (line[i], line[i + step], line[i + 2 * step])
    return sampled


class Checker:
    def __init__(self, app, args):
        self.app, self.args = app, args
        self.failures = 0
        self.repo = os.environ.get('ZC_REPO') or os.path.abspath(os.path.join(HERE, '..', '..'))
        self.old_names = []  # user-facing strings that still say LiveContainer
        self.signer = codesign.Signer(self.repo, args.bundle_id)

    def ok(self, message):
        print(f'  ok    {message}')

    def fail(self, message):
        print(f'  FAIL  {message}')
        self.failures += 1

    def expect(self, condition, message, detail=''):
        if condition:
            self.ok(message)
        else:
            self.fail(f'{message}{": " + detail if detail else ""}')
        return condition

    def files(self):
        for root, dirs, files in os.walk(self.app):
            for f in files:
                path = os.path.join(root, f)
                yield os.path.relpath(path, self.app), path

    def layout(self):
        print('layout')
        want_ext = self.args.extensions == '1'
        missing = [p for p in ALWAYS + (EXTENSIONS if want_ext else []) if not os.path.isfile(os.path.join(self.app, p))]
        self.expect(not missing, f'{len(ALWAYS) + (len(EXTENSIONS) if want_ext else 0)} expected files present',
                    ', '.join(missing))
        if not want_ext:
            present = [p for p in EXTENSIONS if os.path.exists(os.path.join(self.app, os.path.dirname(p)))]
            present += [d for d in ('PlugIns', 'Extensions') if os.path.exists(os.path.join(self.app, d))]
            self.expect(not present, 'no extensions (ZC_EXTENSIONS=0)', ', '.join(present))
        leftovers, unsealed = [], []
        signed = self.args.signing != 'none'
        for root, dirs, _ in os.walk(self.app):
            for d in dirs:
                if d in ('Headers', 'PrivateHeaders', 'Modules') or (d == '_CodeSignature' and not signed):
                    leftovers.append(os.path.relpath(os.path.join(root, d), self.app))
            if signed and root.endswith(codesign.CODE_BUNDLE_SUFFIXES) and \
                    not os.path.isfile(os.path.join(root, '_CodeSignature', 'CodeResources')):
                unsealed.append(os.path.relpath(root, self.app))
        stray = [rel for rel, _ in self.files() if rel.endswith(('.o', '.log', '.swiftmodule', '.h', '.d'))]
        self.expect(not leftovers and not stray, 'no headers, modules, build leftovers'
                    + ('' if signed else ' or signatures'), ', '.join(leftovers + stray))
        if signed:
            self.expect(not unsealed, 'every bundle has _CodeSignature/CodeResources', ', '.join(unsealed))
        want_ss = self.args.sidestore == '1'
        if want_ss:
            missing_ss = [p for p in SIDESTORE_FILES if not os.path.isfile(os.path.join(self.app, p))]
            self.expect(not missing_ss, 'built-in SideStore files present', ', '.join(missing_ss))
            with open(os.path.join(self.app, 'Frameworks/SideStoreApp.framework/Info.plist'), 'rb') as f:
                ss_info = plistlib.load(f)
            self.expect('ALTAppGroups' not in ss_info, 'SideStoreApp.framework Info.plist has no ALTAppGroups')
            # SS 的「更改应用图标」靠框架 Info.plist 的
            # CFBundleAlternateIcons 声明 + 每图标一个 180px
            # 渲染（<Name>Icon60x60@3x.png）与预览图
            # （<Name>@3x.png，SS 选择页按 imageName 读）。打包
            # 剥掉任一，页面就只剩颜色名。全量 car 曾 +12MB 被
            # Jonny 否掉；单渲染包增量守在 3MB 内。瘦身 car 的
            # 重建工程在 Scripts/zc/iconcar-ss（xtool 环境可用
            # 时走 make-ss-car.sh），当前出货走 loose PNG。
            expected_alt = {'BlueIcon', 'DarkIcon', 'HoneydewIcon', 'PrideIcon', 'SandyIcon',
                            'SkyIcon', 'SnowIcon', 'StarburstIcon', 'StormIcon', 'VistaIcon',
                            'WinterIcon'}
            alt_declared = set(ss_info.get('CFBundleIcons', {}).get('CFBundleAlternateIcons', {}))
            alt_declared_pad = set(ss_info.get('CFBundleIcons~ipad', {}).get('CFBundleAlternateIcons', {}))
            self.expect(alt_declared == expected_alt and alt_declared_pad == expected_alt,
                        'SideStore alternate icons declared in framework Info.plist',
                        f'phone={sorted(alt_declared)} pad={sorted(alt_declared_pad)}')
            ss_framework = os.path.join(self.app, 'Frameworks/SideStoreApp.framework')
            alt_files = [f'{name}60x60@3x.png' for name in sorted(expected_alt)]
            alt_files += [f'{name[:-4]}@3x.png' for name in sorted(expected_alt)] + ['App@3x.png']
            alt_missing = [f for f in alt_files if not os.path.isfile(os.path.join(ss_framework, f))]
            self.expect(not alt_missing, 'SideStore alternate icon renditions in framework',
                        ', '.join(alt_missing))
            alt_bytes = sum(os.path.getsize(os.path.join(ss_framework, f))
                            for f in alt_files if os.path.isfile(os.path.join(ss_framework, f)))
            self.expect(alt_bytes < 3 * 1024 * 1024,
                        'SideStore alternate icon pack stays slim (<3MB)',
                        f'{alt_bytes} bytes')
            with open(os.path.join(self.app, 'Metadata.appintents/extract.actionsdata'), encoding='utf-8') as f:
                ss_actions = json.load(f).get('actions', {})
            renamed = [a.get('mangledTypeNameV2') for a in ss_actions.values()]
            self.expect('16SideStoreSupport20RefreshAllAppsIntentV' in renamed
                        and '16SideStoreSupport26RefreshAllAppsWidgetIntentV' in renamed,
                        'SideStore refresh intents point at SideStoreSupport', ', '.join(str(r) for r in renamed))
        stores = [rel for rel, _ in self.files() if STORES.search(rel)
                  and not rel.startswith(('Frameworks/SideStoreApp.framework/', 'Frameworks/SideStoreSupport.framework/'))
                  and rel != 'Frameworks/SideStoreTranslator.dylib'
                  # The built-in AltStore shortcut's official icon.
                  and rel != 'shortcut-altstore.png']
        # The built-in JIT module seed: payload entry exported,
        # StikJIT linked at its 17.4 floor, declaration readable.
        zcjit_image = macho.images(os.path.join(self.app, 'Frameworks/ZCJIT.framework/ZCJIT'))[0]
        self.expect('_ZCJITMain' in zcjit_image.exports(), 'ZCJIT payload exports ZCJITMain')
        self.expect('@rpath/StikJIT.framework/StikJIT' in zcjit_image.dylibs,
                    'ZCJIT links StikJIT', ', '.join(zcjit_image.dylibs))
        self.expect(zcjit_image.build_version == ('iOS', '17.4', self.args.sdk),
                    'ZCJIT records iOS 17.4', str(zcjit_image.build_version))
        stik_image = macho.images(os.path.join(
            self.app, 'Frameworks/ZCJIT.framework/Frameworks/StikJIT.framework/StikJIT'))[0]
        self.expect(stik_image.build_version is not None and stik_image.build_version[1] == '17.4',
                    'StikJIT records iOS 17.4', str(stik_image.build_version))
        with open(os.path.join(self.app, 'ZCJIT.framework.module.json'), encoding='utf-8') as f:
            declaration = json.load(f)
        self.expect(declaration.get('id') == 'app.reiko.zcontainer.jitbuiltin',
                    'ZCJIT module declaration id', str(declaration.get('id')))
        for rel, path in self.files():
            if want_ss and rel.startswith('Frameworks/SideStoreSupport.framework/'):
                continue
            if os.path.basename(rel) == 'Info.plist' and not rel.startswith(PREBUILT):
                with open(path, 'rb') as f:
                    info = plistlib.load(f)
                if rel == 'Info.plist':
                    # Both builds query the built-in shortcuts'
                    # apps (altstore-classic among them) on
                    # purpose; identity() checks the list.
                    info = {k: v for k, v in info.items() if k != 'LSApplicationQueriesSchemes'}
                if want_ss and rel == 'Info.plist':
                    # The combined build declares the sidestore URL
                    # schemes on purpose; identity() checks them. It also
                    # declares SideStore's app groups and background-task
                    # identifiers so the built-in copy can pair, refresh
                    # and keep its data; those P0 declarations are the
                    # host's, by design.
                    info = {k: v for k, v in info.items() if k not in ('CFBundleURLTypes', 'LSApplicationQueriesSchemes', 'ALTAppGroups', 'BGTaskSchedulerPermittedIdentifiers')}
                if STORES.search(repr(info)):
                    stores.append(rel)
        for target in sorted(self.signer.targets):
            entitlements = repr(self.signer.entitlements(target))
            if want_ss:
                # The combined build's targets carry SideStore's and
                # AltStore's app groups so the built-in copy shares its
                # containers; nothing else of theirs may appear.
                for group in ('group.com.SideStore.SideStore', 'group.com.rileytestut.AltStore'):
                    entitlements = entitlements.replace(group, '')
            if STORES.search(entitlements):
                stores.append(f'{target} entitlements')
        if want_ss:
            self.expect(not stores, 'nothing of SideStore or AltStore outside the built-in SideStore', ', '.join(stores))
        else:
            self.expect(not stores, 'nothing of SideStore or AltStore', ', '.join(stores))
        with open(os.path.join(self.repo, LICENSE_LIST), encoding='utf-8') as f:
            licenses = LICENSE_FILE.findall(f.read())
        lacking = [n for n in licenses if not os.path.isfile(os.path.join(self.app, 'Licenses', n))]
        self.expect(licenses and not lacking, f'{len(licenses)} license texts in Licenses/ for the About page',
                    ', '.join(lacking) or f'none named in {LICENSE_LIST}')

    def main_executables(self):
        """{relative path of a bundle's executable: target name} for every code bundle."""
        out = {}
        for root, _, _ in os.walk(self.app):
            info_path = os.path.join(root, 'Info.plist')
            if (root == self.app or root.endswith(codesign.CODE_BUNDLE_SUFFIXES)) and os.path.isfile(info_path):
                with open(info_path, 'rb') as f:
                    exe = plistlib.load(f).get('CFBundleExecutable', '')
                target = 'LiveContainer' if root == self.app else os.path.splitext(os.path.basename(root))[0]
                out[os.path.relpath(os.path.join(root, exe), self.app)] = target
        return out

    def signature(self, rel, image, target):
        """Checks one slice's signature against --signing; returns a summary."""
        blobs = image.signature_blobs()
        if self.args.signing == 'none':
            if blobs and not rel.startswith(PREBUILT):  # those come with their vendors' signatures
                self.fail(f'{rel}: has a code signature in an unsigned build')
            return None
        if self.args.signing == 'other' or target is None:
            unsigned = os.path.basename(rel) in self.signer.unsigned and self.args.signing == 'adhoc'
            if unsigned and blobs:
                self.fail(f'{rel}: signed, but Xcode leaves it unsigned (no Code Sign On Copy)')
            elif not unsigned and not blobs:
                self.fail(f'{rel}: not signed')
            return 'unsigned' if unsigned else 'signed'
        if not blobs:
            self.fail(f'{rel}: not signed')
            return None
        want = self.signer.entitlements(target)
        have = plistlib.loads(blobs[5][8:]) if 5 in blobs else None
        if have != want:
            if have is None or want is None:
                detail = f'{"no" if have is None else len(have)} entitlements, expected {"none" if want is None else len(want)}'
            else:
                detail = ', '.join(sorted(k for k in set(have) | set(want) if have.get(k) != want.get(k)))
            self.fail(f'{rel}: entitlements differ from {target}\'s CODE_SIGN_ENTITLEMENTS: {detail}')
        elif want is not None and 7 not in blobs:
            self.fail(f'{rel}: no DER entitlements')
        return f'{len(want)} entitlements' if want is not None else 'signed'

    def binaries(self):
        print('Mach-O')
        frameworks = set(os.listdir(os.path.join(self.app, 'Frameworks')))
        executables = self.main_executables()
        built = signed = with_entitlements = 0
        for rel, path in sorted(self.files()):
            if not macho.is_macho(path):
                continue
            for image in macho.images(path):
                bv = image.build_version
                summary = self.signature(rel, image, executables.get(rel))
                signed += summary not in (None, 'unsigned')
                with_entitlements += bool(summary and summary.endswith('entitlements'))
                if rel.startswith(PREBUILT):
                    self.ok(f'{rel}: prebuilt, {bv[0]} minos {bv[1]} sdk {bv[2]}' if bv else f'{rel}: prebuilt')
                    continue
                built += 1
                expected = ('iOS', self.args.min_ios, self.args.sdk)
                if image.cputype != macho.CPU_ARM64 or bv != expected:
                    self.fail(f'{rel}: cpu {image.cputype:#x}, {bv}, expected arm64 {expected}')
                for dep in image.dylibs:
                    if dep.startswith('@rpath/') and dep.split('/')[1] not in frameworks:
                        self.fail(f'{rel}: links {dep}, which is not in Frameworks/')
                if rel in ONLY_LINKS and image.dylibs != ONLY_LINKS[rel]:
                    self.fail(f'{rel}: links {image.dylibs}, expected only {ONLY_LINKS[rel]}')
                if rel in NO_UIKIT and UIKIT in image.dylibs:
                    self.fail(f'{rel}: links UIKit, which must not load at launch')
                if image.filetype == 2 and not image.has_main:
                    self.fail(f'{rel}: executable without LC_MAIN')
                if '.appex/' in rel and image.filetype == 2 and not self.starts_in_extension_main(image):
                    self.fail(f'{rel}: does not start in NSExtensionMain')
                for symbol in EXPORTS.get(rel, []):
                    self.expect(symbol in image.exports(), f'{rel} exports {symbol}')
        self.expect(built > 0, f'{built} binaries built here: arm64, iOS minos {self.args.min_ios}, sdk {self.args.sdk}, '
                    'embedded @rpath dependencies, executables have LC_MAIN, extensions start in NSExtensionMain')
        self.ok(f'links: {", ".join(ONLY_LINKS)} loads only libSystem; {", ".join(NO_UIKIT)} do not load UIKit')
        if self.args.signing != 'none':
            self.ok(f'{signed} binaries signed ({self.args.signing}), {with_entitlements} with their target\'s entitlements'
                    + (f', unsigned as in Xcode: {", ".join(sorted(self.signer.unsigned))}'
                       if self.args.signing == 'adhoc' else ''))

    @staticmethod
    def starts_in_extension_main(image):
        """The entry point is NSExtensionMain: either the binary's own (LiveProcess
        defines one) or Foundation's, reached through an import stub."""
        entry = image.entry_offset
        if entry is None:
            return False
        if image.export_offsets().get('_NSExtensionMain') == entry:
            return True
        return any(sect in ('__stubs', '__auth_stubs') and offset <= entry < offset + size
                   for _, sect, offset, size in image.sections())

    def plists(self):
        print('Info.plist')
        app_info = None
        repo = self.repo
        for rel, path in sorted(self.files()):
            if os.path.basename(rel) != 'Info.plist':
                continue
            bundle = os.path.dirname(rel)
            try:
                with open(path, 'rb') as f:
                    info = plistlib.load(f)
            except Exception as e:  # noqa: BLE001
                self.fail(f'{rel}: does not parse ({e})')
                continue
            if rel.startswith(PREBUILT):
                continue
            if '.storyboardc/' in rel:
                # A compiled storyboard's Info.plist maps its nibs; it is
                # not a code bundle and carries no executable.
                self.ok(f'{rel}: storyboard bundle')
                continue
            problems = [k for k in REQUIRED_KEYS if k not in info]
            if info.get('MinimumOSVersion') != self.args.min_ios:
                problems.append(f'MinimumOSVersion={info.get("MinimumOSVersion")}')
            if info.get('CFBundleSupportedPlatforms') != ['iPhoneOS']:
                problems.append('CFBundleSupportedPlatforms')
            exe = os.path.join(self.app, bundle, info.get('CFBundleExecutable', ''))
            if not macho.is_macho(exe):
                problems.append(f'CFBundleExecutable {info.get("CFBundleExecutable")} is not a Mach-O')
            if re.search(r'\$[({][A-Za-z_]', repr(info)):
                problems.append('unresolved $(...)')
            if info.get('DTPlatformVersion') != self.args.sdk or info.get('DTSDKName') != f'iphoneos{self.args.sdk}':
                problems.append(f'SDK {info.get("DTSDKName")}, expected iphoneos{self.args.sdk}')
            problems += [f'{k} is not a dictionary' for k, v in info.items() if k.endswith('Dictionary')
                         and not isinstance(v, dict) and k not in self.template_keys(bundle)]
            if bundle.endswith('.appex'):
                name = os.path.basename(bundle)[:-6]
                if info.get('CFBundleIdentifier') != f'{self.args.bundle_id}.{name}':
                    problems.append(f'CFBundleIdentifier={info.get("CFBundleIdentifier")}')
                if 'NSExtension' not in info and 'EXAppExtensionAttributes' not in info:
                    problems.append('no NSExtension')
                if name == 'ShareExtension' and info.get('CFBundleDisplayName') != (self.args.display_name or NAME):
                    # The share sheet names the app by its share extension's display name.
                    problems.append(f'CFBundleDisplayName={info.get("CFBundleDisplayName")}, '
                                    f'expected {self.args.display_name or NAME}')
                if name == 'LiveProcess':
                    settings = pbxproj.Project(repo).settings('LiveProcess')
                    wanted = [k[len('INFOPLIST_KEY_'):] for k in settings.keys()
                              if k.startswith('INFOPLIST_KEY_') and k.endswith('UsageDescription')]
                    lacking = [k for k in wanted if k not in info]
                    problems += [f'missing {k}' for k in lacking]
                    if not lacking:
                        self.ok(f'{rel}: all {len(wanted)} permission strings from project.pbxproj')
            if bundle == '':
                app_info = info
            if not bundle.endswith('.framework'):  # frameworks keep their module names
                self.old_names += [f'{rel}: {k}' for k, v in info.items()
                                   if (k in VISIBLE_KEYS or k.endswith('UsageDescription')) and says_old_name(v)]
            self.expect(not problems, f'{rel}: {info.get("CFBundleIdentifier")} {info.get("CFBundleShortVersionString")}'
                        f' ({info.get("CFBundleVersion")})', ', '.join(problems))
        if app_info is None:
            return self.fail('Info.plist: missing')
        self.app_info = app_info
        self.expect(app_info.get('CFBundleIdentifier') == self.args.bundle_id, f'app bundle ID {self.args.bundle_id}',
                    str(app_info.get('CFBundleIdentifier')))
        name = self.args.display_name or NAME
        self.expect(app_info.get('CFBundleDisplayName') == name, f'display name "{name}"',
                    str(app_info.get('CFBundleDisplayName')))
        self.expect(str(app_info.get('LCVersionInfo', '')).startswith('Release ('), f'LCVersionInfo "{app_info.get("LCVersionInfo")}"')
        self.expect(app_info.get('ZeusCompanion') == ZEUS_COMPANION, f'ZeusCompanion marker {ZEUS_COMPANION}',
                    str(app_info.get('ZeusCompanion')))
        # Zeus hands IPAs over as zcontainer://install?url=http://127.0.0.1:<port>/..., which
        # App Transport Security only lets through with local networking allowed.
        ats = app_info.get('NSAppTransportSecurity', {})
        self.expect(ats.get('NSAllowsLocalNetworking') is True,
                    'App Transport Security allows local networking (Zeus\'s http://127.0.0.1 install links)',
                    str(ats))
        icons = app_info.get('CFBundleIcons', {}).get('CFBundlePrimaryIcon', {}).get('CFBundleIconFiles', [])
        icons += app_info.get('CFBundleIcons~ipad', {}).get('CFBundlePrimaryIcon', {}).get('CFBundleIconFiles', [])
        icons.append(app_info.get('CFBundleIconFile', ''))
        names = os.listdir(self.app)
        lacking = [i for i in icons if not any(n.startswith(i) and n.endswith('.png') for n in names)]
        self.expect(icons and not lacking,
                    f'icons {sorted(set(icons))} are loose PNGs', ', '.join(lacking))
        # The icon's dark and tinted variants live in the prebuilt
        # Assets.car, which the primary icon names in both icon
        # dictionaries, as actool lists it. Upstream's dark variant is the
        # same pink-grid original as the light one; the tinted variant is
        # its greyscale-on-black counterpart.
        icon_names = [app_info.get(key, {}).get('CFBundlePrimaryIcon', {}).get('CFBundleIconName')
                      for key in ('CFBundleIcons', 'CFBundleIcons~ipad')]
        self.expect(icon_names == ['ZCAppIcon', 'ZCAppIcon'] and 'Assets.car' in names,
                    'Assets.car holds the icon variants (ZCAppIcon named for iPhone and iPad)',
                    f'names {icon_names}, car {"Assets.car" in names}')
        # Launch first frame (2.0.0.49): the storyboard carries the
        # icon itself, so the system's first frame is the
        # ZCLaunchBackground field with ZCLaunchIcon on it. Gate on
        # the built artifacts, not on claims: the storyboardc nib
        # must reference both names, and the car must hold the
        # launch icon (light and dark) and the background color
        # with its exact components (rose in light, black in dark).
        self.expect(app_info.get('UILaunchStoryboardName') == 'LaunchScreen',
                    'launch storyboard named in Info.plist', str(app_info.get('UILaunchStoryboardName')))
        sb_dir = os.path.join(self.app, 'LaunchScreen.storyboardc')
        nib_bytes = b''
        if os.path.isdir(sb_dir):
            for fn in sorted(os.listdir(sb_dir)):
                if fn.endswith('.nib'):
                    nib_bytes += open(os.path.join(sb_dir, fn), 'rb').read()
        self.expect(b'ZCLaunchIcon' in nib_bytes and b'ZCLaunchBackground' in nib_bytes,
                    'launch storyboard nib references ZCLaunchIcon on ZCLaunchBackground',
                    f'storyboardc {os.path.isdir(sb_dir)}, nib {len(nib_bytes)} bytes')
        try:
            car_renditions = {}
            with open(os.path.join(self.app, 'Assets.car'), 'rb') as f:
                car_data = f.read()
            magic, _ver, _nb, ioff, _ilen, voff, _vlen = struct.unpack('>8sIIIIII', car_data[:32])
            assert magic == b'BOMStore'
            count, = struct.unpack('>I', car_data[ioff:ioff + 4])
            blocks = [struct.unpack('>II', car_data[ioff + 4 + i * 8: ioff + 12 + i * 8]) for i in range(count)]
            def block(i):
                off, length = blocks[i]
                return car_data[off:off + length]
            variables = {}
            p = voff
            vcount, = struct.unpack('>I', car_data[p:p + 4]); p += 4
            for _ in range(vcount):
                idx, = struct.unpack('>I', car_data[p:p + 4]); p += 4
                nl = car_data[p]; p += 1
                variables[car_data[p:p + nl].decode()] = idx; p += nl
            tb = block(variables['RENDITIONS'])
            _m, _v, child, _bs, _pc = struct.unpack('>4sIIII', tb[:20])
            entries = []
            def walk(node_idx):
                nb = block(node_idx)
                isleaf, cnt, forward, _backward = struct.unpack('>HHII', nb[:12])
                pairs = [struct.unpack('>II', nb[12 + i * 8: 20 + i * 8]) for i in range(cnt)]
                if isleaf:
                    entries.extend(pairs)
                else:
                    for _k, v in pairs:
                        walk(v)
                if forward:
                    walk(forward)
            walk(child)
            for kidx, _vidx in entries:
                kb = block(kidx)
                rname = kb[40:120].split(b'\x00')[0].decode('utf-8', 'replace')
                car_renditions.setdefault(rname, []).append(kb)
            launch_icons = [n for n in ('ZCLaunchIcon@2x.png', 'ZCLaunchIcon@3x.png',
                                         'ZCLaunchIconDark@2x.png', 'ZCLaunchIconDark@3x.png')
                            if n in car_renditions]
            bg_colors = []
            for kb in car_renditions.get('ZCLaunchBackground', []):
                comps = tuple(round(struct.unpack('<d', kb[off:off + 8])[0], 3) for off in (228, 236, 244))
                bg_colors.append(comps)
            self.expect(len(launch_icons) == 4,
                        'Assets.car holds ZCLaunchIcon light and dark at 2x and 3x', ', '.join(launch_icons))
            self.expect(sorted(bg_colors) == [(0.0, 0.0, 0.0), (0.902, 0.294, 0.682)],
                        'ZCLaunchBackground is rose in light and black in dark', str(bg_colors))
        except Exception as e:  # noqa: BLE001
            self.fail(f'launch first-frame car gate: {e}')
        # The loose 1024 icon (and with it the picker's preview) must be the
        # upstream original artwork, not a re-render.
        try:
            sampled = png_pixels(os.path.join(self.app, 'ZCAppIcon.png'), ICON_PIXELS)
            off = [f'{point} is {sampled.get(point)}, expected {want}' for point, want in ICON_PIXELS.items()
                   if sampled.get(point) is None or any(abs(got - expected) > 10
                                                        for got, expected in zip(sampled[point], want))]
            self.expect(not off, 'ZCAppIcon.png is the upstream original icon (sampled pixels)', ', '.join(off))
        except Exception as e:  # noqa: BLE001
            self.fail(f'ZCAppIcon.png pixels: {e}')
        # The icons Settings > Home Screen offers, which iOS finds by these names.
        alternates = {}
        for key in ('CFBundleIcons', 'CFBundleIcons~ipad'):
            for name, entry in app_info.get(key, {}).get('CFBundleAlternateIcons', {}).items():
                alternates.setdefault(name, []).extend(entry.get('CFBundleIconFiles', []))
        missing = sorted({f for files in alternates.values() for f in files
                          if not any(n.startswith(f) and n.endswith('.png') for n in names)})
        self.expect(alternates and not missing, f'{len(alternates)} alternate icons are loose PNGs ({", ".join(sorted(alternates))})',
                    ', '.join(missing))
        intents = os.path.join(self.app, 'PlugIns', 'LaunchAppExtension.appex', 'Metadata.appintents')
        if os.path.isdir(intents):
            try:
                with open(os.path.join(intents, 'extract.actionsdata'), encoding='utf-8') as f:
                    metadata = json.load(f)
                actions = sorted(metadata['actions'])
                self.old_names += [f'LaunchAppExtension Metadata.appintents: "{text[:40]}"'
                                   for text in strings_in(metadata) if says_old_name(text)]
                with open(os.path.join(intents, 'version.json'), encoding='utf-8') as f:
                    version = json.load(f)['version']
                self.ok(f'LaunchAppExtension Metadata.appintents: version {version}, actions {actions}')
            except (OSError, ValueError, KeyError) as e:
                self.fail(f'LaunchAppExtension Metadata.appintents does not parse ({e})')

    def identity(self):
        """zContainer's own URL scheme, name, keychain groups and app group, and no
        user-facing string left that says LiveContainer."""
        print('identity')
        info = getattr(self, 'app_info', None)
        if info is None:
            return self.fail('no main Info.plist to check')
        schemes = [s for t in info.get('CFBundleURLTypes', []) for s in t.get('CFBundleURLSchemes', [])]
        queried = info.get('LSApplicationQueriesSchemes', [])
        # LiveContainer reads its own scheme as the first one; Zeus adds its scheme after it.
        scheme = self.args.url_scheme
        self.expect(schemes[:1] == [scheme], f'first URL scheme {scheme}://', ', '.join(schemes))
        old = [s for s in schemes + queried if OLD_NAME.search(s)]
        self.expect(not old, 'no livecontainer URL scheme declared or queried', ', '.join(old))
        wanted = [scheme] + OTHER_QUERIED_SCHEMES + (['localdevvpn', 'sidestore'] if self.args.sidestore == '1' else [])
        self.expect(queried == wanted, f'queried schemes {", ".join(wanted)}', ', '.join(queried))
        if self.args.sidestore == '1':
            self.expect('sidestore' in schemes and f'sidestore-{self.args.bundle_id}' in schemes,
                        'sidestore URL schemes declared', ', '.join(schemes))
        self.expect(info.get('CFBundleName') == NAME, f'CFBundleName "{NAME}"', str(info.get('CFBundleName')))
        wanted_groups = [KEYCHAIN_GROUP] + [f'{KEYCHAIN_GROUP}.{i}' for i in range(1, KEYCHAIN_GROUP_COUNT)]
        for target in sorted(self.signer.targets):
            entitlements = self.signer.entitlements(target)
            if entitlements is None:
                continue
            groups = entitlements.get('keychain-access-groups')
            if groups is not None:
                teams = {g.split('.', 1)[0] for g in groups}
                suffixes = [g.split('.', 1)[1] for g in groups]
                self.expect(len(teams) == 1 and suffixes == wanted_groups,
                            f'{target}: {len(groups)} keychain groups <team>.{KEYCHAIN_GROUP}, .1 to .{KEYCHAIN_GROUP_COUNT - 1}',
                            ', '.join(sorted(set(suffixes) ^ set(wanted_groups))[:5]))
            app_groups = entitlements.get('com.apple.security.application-groups')
            if app_groups is not None:
                # The standalone build carries no SideStore, so its
                # targets keep only zContainer's own group.
                wanted_app_groups = APP_GROUPS if self.args.sidestore == '1' else APP_GROUPS[:1]
                self.expect(app_groups == wanted_app_groups, f'{target}: app groups {", ".join(wanted_app_groups)}', ', '.join(app_groups))
        self.expect(not self.old_names, 'no user-facing string says LiveContainer (credits and links to it aside)',
                    ', '.join(self.old_names[:10]) + (f' and {len(self.old_names) - 10} more'
                                                      if len(self.old_names) > 10 else ''))

    def template_keys(self, bundle):
        """Keys the target's own Info.plist file sets (upstream's choices, kept as
        they are), as opposed to the ones the build adds."""
        target = 'LiveContainer' if bundle == '' else os.path.splitext(os.path.basename(bundle))[0]
        if target not in self.signer.targets:
            return set()
        template = self.signer.project.settings(target).get('INFOPLIST_FILE')
        if not template:
            return set()
        with open(os.path.join(self.repo, template), 'rb') as f:
            return set(plistlib.load(f))

    def strings(self):
        print('localization')
        tables = {}
        stores = []
        for entry in sorted(os.listdir(self.app)):
            path = os.path.join(self.app, entry, 'Localizable.strings')
            if entry.endswith('.lproj') and os.path.isfile(path):
                with open(path, 'rb') as f:
                    table = plistlib.load(f)
                tables[entry[:-6]] = set(table)
                dict_path = path + 'dict'
                if os.path.isfile(dict_path):
                    with open(dict_path, 'rb') as f:
                        plurals = plistlib.load(f)
                    tables[entry[:-6]] |= set(plurals)
                    table = {**table, **plurals}
                stores += [f'{entry}: {k}' for k, v in table.items() if STORES.search(k + repr(v))]
                self.old_names += [f'{entry}/Localizable: {k}' for k, v in table.items()
                                   if not k.startswith(CREDIT_KEYS) and says_old_name(v)]
        if not self.expect('en' in tables, 'en.lproj/Localizable.strings'):
            return
        short = {lang: len(tables['en'] - keys) for lang, keys in tables.items() if tables['en'] - keys}
        self.expect(not short, f'{len(tables)} languages, each with all {len(tables["en"])} keys', str(short))
        # Every zc.* key the code looks up must be in the
        # tables (2.0.0.57): a missing key shows the raw
        # key on screen, which shipped more than once
        # because nothing compared code against tables.
        # The scan takes every zc.* string literal in
        # code, not just .loc call sites — keys reach
        # the screen through variables, menus and
        # navigation titles too. The literals that are
        # not localization keys (defaults keys, queue
        # labels) are named here; anything else missing
        # from the tables fails the build.
        non_localization = {
            'zc.shortcutDarkIcons.v1', 'zc.shortcutsSeeded.v1',
            'zc.translatorEnabled', 'zc.zcsslog',
            'zc.zcdroid.appSwitchCount', 'zc.zcdroid.appSwitchWindowStart',
            'zc.zcdroid.enabled', 'zc.zcdroid.lastAPKBundleID',
            'zc.zcdroid.lastAPKOpenedAt', 'zc.zcdroid.previousAPKBundleID',
            'zc.zcdroid.navBar.appHidden', 'zc.zcdroid.navBar.appStatusHidden',
            'zc.zcdroid.navBar.collapsed', 'zc.zcdroid.navBar.enabled',
        }
        used = set()
        for folder in ('LiveContainerSwiftUI', 'LiveContainer', 'SideStoreSupport', 'LaunchAppExtension'):
            for root, _, files in os.walk(os.path.join(self.repo, folder)):
                for name in files:
                    if not name.endswith(('.swift', '.m')):
                        continue
                    with open(os.path.join(root, name), encoding='utf-8', errors='ignore') as f:
                        text = f.read()
                    used |= set(re.findall(r'"(zc\.[A-Za-z0-9_.]+)"', text))
        used -= non_localization
        missing_keys = sorted(used - tables['en'])
        self.expect(not missing_keys, f'all {len(used)} zc.* keys used in code are localized',
                    ', '.join(missing_keys[:20]))
        self.expect(not stores, 'no string mentions SideStore or AltStore', ', '.join(stores[:10]))
        infoplist = [e for e in os.listdir(self.app) if os.path.isfile(os.path.join(self.app, e, 'InfoPlist.strings'))]
        for entry in infoplist:
            with open(os.path.join(self.app, entry, 'InfoPlist.strings'), 'rb') as f:
                table = plistlib.load(f)
            self.old_names += [f'{entry}/InfoPlist: {k}' for k, v in table.items() if says_old_name(v)]
        self.ok(f'{len(infoplist)} InfoPlist.strings')


    def permissions(self, source_path):
        # AltStore refuses installs whose entitlements/privacy keys the
        # source never declared; keep apps.json appPermissions covering the IPA.
        import inject_permissions
        if not self.args.path.endswith('.ipa'):
            self.fail('--source gate needs an .ipa input')
            return
        need = inject_permissions.ipa_permissions(self.args.path)
        with open(source_path) as f:
            source = json.load(f)
        declared = (source['apps'][0].get('appPermissions') or {})
        # No placeholder screenshots (Jonny, 2026-12-21): the
        # template's screenshots/1.png showed as an empty frame
        # in the source intro. Real screenshots only.
        shots = []
        for app in source.get('apps', []):
            shots += app.get('screenshotURLs') or []
            for ver in app.get('versions') or []:
                shots += ver.get('screenshotURLs') or []
        placeholders = [s for s in shots if s.endswith('screenshots/1.png')]
        self.expect(not placeholders, 'source has no placeholder screenshots',
                    f'placeholder: {placeholders}')
        missing_ent = [e for e in need['entitlements'] if e not in declared.get('entitlements', [])]
        missing_priv = [k for k in need['privacy'] if k not in declared.get('privacy', {})]
        self.expect(not missing_ent, f'source declares all {len(need["entitlements"])} entitlements',
                    f'missing: {missing_ent}')
        self.expect(not missing_priv, f'source declares all {len(need["privacy"])} privacy keys',
                    f'missing: {missing_priv}')


def main():
    env = os.environ
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('path', help='LiveContainer.app or an .ipa')
    parser.add_argument('--bundle-id', default=env.get('ZC_BUNDLE_ID', 'app.reiko.zcontainer'))
    parser.add_argument('--extensions', default=env.get('ZC_EXTENSIONS', '1'), choices=['0', '1'])
    parser.add_argument('--sidestore', default=env.get('ZC_SIDESTORE', '1'), choices=['0', '1'])
    parser.add_argument('--display-name', default=env.get('ZC_DISPLAY_NAME', ''))
    parser.add_argument('--url-scheme', default=env.get('ZC_URL_SCHEME') or 'zcontainer')
    parser.add_argument('--min-ios', default=env.get('ZC_MIN_IOS', '17.0'))
    parser.add_argument('--sdk', default=env.get('ZC_RECORDED_SDK', '26.2'), help='SDK version the binaries record')
    parser.add_argument('--source', default='', help='apps.json to verify appPermissions against the IPA')
    parser.add_argument('--signing', choices=['adhoc', 'none', 'other'],
                        default='none' if env.get('ZC_ADHOC_SIGN') == '0' else 'adhoc',
                        help='adhoc: the build\'s own signatures; none: unsigned; other: re-signed by another tool')
    args = parser.parse_args()

    tmp = None
    app = args.path
    if app.endswith('.ipa'):
        tmp = tempfile.mkdtemp(prefix='zc-check-')
        with zipfile.ZipFile(app) as z:
            z.extractall(tmp)
        apps = [e for e in os.listdir(os.path.join(tmp, 'Payload')) if e.endswith('.app')]
        if len(apps) != 1:
            sys.exit(f'error: {app} should hold one Payload/*.app, has {apps}')
        app = os.path.join(tmp, 'Payload', apps[0])
    try:
        print(f'Checking {args.path}')
        checker = Checker(os.path.abspath(app), args)
        checker.layout()
        checker.binaries()
        checker.plists()
        checker.strings()
        checker.identity()
        if args.source:
            checker.permissions(args.source)
    finally:
        if tmp:
            shutil.rmtree(tmp)
    if checker.failures:
        sys.exit(f'error: {checker.failures} check(s) failed')
    print('All checks passed')


if __name__ == '__main__':
    main()
