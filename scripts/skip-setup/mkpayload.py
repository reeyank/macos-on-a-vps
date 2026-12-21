"""Build the files that let macOS skip Setup Assistant: a local user, .AppleSetupDone, sshd on, autologin.
Writes a tree under OUT mirroring the Data volume root."""
import hashlib, os, plistlib, sys, uuid
out, user, pw = sys.argv[1], sys.argv[2], sys.argv[3]
uid = '501'
def w(path, data, mode=0o644):
    p = os.path.join(out, path.lstrip('/')); os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, 'wb').write(data); os.chmod(p, mode)
salt = os.urandom(32); iters = 45000
entropy = hashlib.pbkdf2_hmac('sha512', pw.encode(), salt, iters, 128)
shadow = plistlib.dumps({'SALTED-SHA512-PBKDF2': {'entropy': entropy, 'iterations': iters, 'salt': salt}}, fmt=plistlib.FMT_BINARY)
rec = {
    'name': [user], 'realname': [user], 'uid': [uid], 'gid': ['20'],
    'home': [f'/Users/{user}'], 'shell': ['/bin/zsh'], 'passwd': ['********'],
    'generateduid': [str(uuid.uuid4()).upper()],
    'authentication_authority': [';ShadowHash;HASHLIST:<SALTED-SHA512-PBKDF2>'],
    'ShadowHashData': [shadow],
}
w(f'private/var/db/dslocal/nodes/Default/users/{user}.plist', plistlib.dumps(rec, fmt=plistlib.FMT_BINARY), 0o600)
w('private/var/db/.AppleSetupDone', b'', 0o644)
def old(name):
    f = os.environ.get('OLD_DIR', '.') + '/' + name
    return plistlib.load(open(f, 'rb')) if os.path.exists(f) else {}
dis = old('old-disabled.plist'); dis['com.openssh.sshd'] = False
# first-login hogs on a 4-vCPU TCG guest (seen at load ~600: mobileassetd, linkd, fontworker, mds, softwareupdated)
SYSTEM_OFF = ['com.apple.metadata.mds', 'com.apple.metadata.mds.index', 'com.apple.metadata.mds.scan',
  'com.apple.mobileassetd', 'com.apple.mobileassetd.v2', 'com.apple.softwareupdated', 'com.apple.mobile.softwareupdated',
  'com.apple.ReportMemoryException', 'com.apple.biomed', 'com.apple.modelmanagerd', 'com.apple.aned',
  'com.apple.ecosystemd', 'com.apple.ecosystemanalyticsd', 'com.apple.triald.system', 'com.apple.cloudd']
for k in SYSTEM_OFF: dis[k] = True
USER_OFF = ['com.apple.linkd', 'com.apple.homed', 'com.apple.photoanalysisd', 'com.apple.mediaanalysisd',
  'com.apple.suggestd', 'com.apple.knowledge-agent', 'com.apple.knowledgeconstructiond', 'com.apple.BiomeAgent',
  'com.apple.biomesyncd', 'com.apple.Siri.agent', 'com.apple.assistantd', 'com.apple.assistant_service',
  'com.apple.assistant_cdmd', 'com.apple.siriactionsd', 'com.apple.siriappintentsd', 'com.apple.siriinferenced',
  'com.apple.siriknowledged', 'com.apple.sirittsd', 'com.apple.siriusergroundingd', 'com.apple.SiriTTSTrainingAgent',
  'com.apple.intelligencecontextd', 'com.apple.intelligenceflowd', 'com.apple.intelligenceplatformd',
  'com.apple.intelligencetasksd', 'com.apple.generativeexperiencesd', 'com.apple.GenerativeFunctions.agentstored',
  'com.apple.corespotlightd', 'com.apple.corespotlightservice', 'com.apple.managedcorespotlightd',
  'com.apple.spotlightknowledged', 'com.apple.spotlightknowledged.importer', 'com.apple.spotlightknowledged.updater',
  'com.apple.Spotlight', 'com.apple.triald', 'com.apple.parsecd', 'com.apple.parsec-fbf', 'com.apple.duetexpertd',
  'com.apple.cloudd', 'com.apple.bird', 'com.apple.itunescloudd', 'com.apple.newsd', 'com.apple.weatherd',
  'com.apple.photolibraryd', 'com.apple.mlhostd', 'com.apple.recentsd', 'com.apple.translationd',
  'com.apple.visualintelligenced', 'com.apple.callintelligenced', 'com.apple.ecosystemagent',
  'com.apple.SoftwareUpdateNotificationManager', 'com.apple.AddressBook.AssistantService', 'com.apple.amp.mediasharingd',
  'com.apple.metadata.mdbulkimport', 'com.apple.metadata.mdwrite', 'com.apple.metadata.mdflagwriter']
w(f'private/var/db/com.apple.xpc.launchd/disabled.{uid}.plist', plistlib.dumps({k: True for k in USER_OFF}), 0o644)
w('.metadata_never_index', b'', 0o644)
w(f'Users/{user}/Library/Preferences/com.apple.universalaccess.plist',
  plistlib.dumps({'reduceMotion': True, 'reduceTransparency': True}, fmt=plistlib.FMT_BINARY), 0o600)
w(f'Users/{user}/Library/Preferences/com.apple.SetupAssistant.plist', plistlib.dumps({
  'DidSeeCloudSetup': True, 'DidSeePrivacy': True, 'DidSeeSiriSetup': True, 'DidSeeScreenTime': True,
  'DidSeeAppearanceSetup': True, 'DidSeeAccessibility': True, 'DidSeeIntelligence': True, 'DidSeeTouchIDSetup': True,
  'DidSeeActivationLock': True, 'DidSeeTrueTonePrivacy': True, 'DidSeeApplePaySetup': True, 'DidSeeAvatarSetup': True,
  'DidSeeLockdownMode': True, 'DidSeeTermsOfAddress': True, 'DidSeeWallpaperSetup': True,
  'SkipFirstLoginOptimization': True, 'LastSeenCloudProductVersion': '27.3', 'LastSeenBuddyBuildVersion': '26C62',
  'LastPreLoginTasksPerformedBuild': '26C62', 'LastPreLoginTasksPerformedVersion': '27.3'}, fmt=plistlib.FMT_BINARY), 0o600)
w('private/var/db/com.apple.xpc.launchd/disabled.plist', plistlib.dumps(dis), 0o644)
# Keyboard Setup Assistant opens at first login for any keyboard macOS has no type for. QEMU's usb-kbd
# (hw/usb/dev-hid.c) is USB 0627:0001; keys are "<productID>-<vendorID>-0" in decimal, 40 = ANSI.
kbt = old('old-com.apple.keyboardtype.plist'); kbt.setdefault('keyboardtype', {})['1-1575-0'] = 40
w('Library/Preferences/com.apple.keyboardtype.plist', plistlib.dumps(kbt), 0o644)
lw = old('old-com.apple.loginwindow.plist'); lw.update({'autoLoginUser': user, 'lastUserName': user, 'autoLoginUserScreenLocked': False})  # 27.3 otherwise lands at the lock screen with the session behind it (Dock/Finder run, no desktop)
w('Library/Preferences/com.apple.loginwindow.plist', plistlib.dumps(lw, fmt=plistlib.FMT_BINARY), 0o644)
key = [0x7D, 0x89, 0x52, 0x23, 0xD2, 0xBC, 0xDD, 0xEA, 0xA3, 0xB9, 0x1F]
b = pw.encode(); n = ((len(b) // 12) + 1) * 12; b = b + b'\0' * (n - len(b))
w('private/etc/kcpassword', bytes(c ^ key[i % len(key)] for i, c in enumerate(b)), 0o600)
w(f'Users/{user}/.skipbuddy', b'', 0o644)
# No display sleep: the default 10 min passes before a TCG first login draws its desktop, and the
# reims display does not come back on (pmset log: "Display is turned off" at +10:09, presents frozen).
pm = old('old-com.apple.PowerManagement.plist')
ac = pm.setdefault('AC Power', {})
ac.update({'Display Sleep Timer': 0, 'System Sleep Timer': 0, 'Disk Sleep Timer': 0})
w('Library/Preferences/com.apple.PowerManagement.plist', plistlib.dumps(pm, fmt=plistlib.FMT_BINARY), 0o644)
# loginwindow runs UserAccountUpdater (first-login migration plugins: Reminders, ScreenTime, Seeding,
# TextInput...) until the user's loginwindow domain carries this build's version stamps; on 4 TCG
# vCPUs that held the Dock for 15-30 min. Numbers as loginwindow writes them (27.3 -> 0x1b030000,
# 26C62 -> 26<<21 | 2<<16 | 62<<5).
import re
sv = old('old-SystemVersion.plist')
ver = os.environ.get('OS_VERSION') or sv.get('ProductVersion', '27.3')
build = os.environ.get('OS_BUILD') or sv.get('ProductBuildVersion', '26C62')
vp = [int(x) for x in ver.split('.')] + [0, 0]
bm = re.fullmatch(r'(\d+)([A-Z])(\d+)([a-z]?)', build)
stamps = {'SystemVersionStampAsString': ver, 'SystemVersionStampAsNumber': vp[0] << 24 | vp[1] << 16 | vp[2] << 8,
          'BuildVersionStampAsString': build}
if bm:
    stamps['BuildVersionStampAsNumber'] = (int(bm[1]) << 21 | (ord(bm[2]) - 65) << 16 | int(bm[3]) << 5
                                           | (ord(bm[4]) - 96 if bm[4] else 0))
w(f'Users/{user}/Library/Preferences/loginwindow.plist', plistlib.dumps(stamps, fmt=plistlib.FMT_BINARY), 0o600)
adm = old('old-admin.plist')
if adm:
    if user not in adm.setdefault('users', []): adm['users'].append(user)
    adm.setdefault('groupmembers', []).append(rec['generateduid'][0])
    w('private/var/db/dslocal/nodes/Default/groups/admin.plist', plistlib.dumps(adm, fmt=plistlib.FMT_BINARY), 0o600)
# the speed-wall track's freezer: a root LaunchDaemon that SIGSTOPs the non-essential daemons (measured 5.2x faster
# Calculator cold launch, boot 495 -> 398 s on TCG). Lists: freeze-early.txt from boot, freeze-names.txt
# once Dock and Finder run (never before: login and WindowServer wait on several of them).
fz = os.environ.get('FREEZER_DIR')
if fz:
    w('Library/LaunchDaemons/com.macl.freezer.plist', open(fz + '/com.macl.freezer.plist', 'rb').read(), 0o644)
    w('Library/macl/freezer.sh', open(fz + '/freezer.sh', 'rb').read(), 0o755)
    w('Library/macl/freeze-early.txt', open(fz + '/freeze-early.txt', 'rb').read(), 0o644)
    w('Library/macl/freeze-names.txt', open(fz + '/freeze-names.txt', 'rb').read(), 0o644)
# bench2: bench-only root command runner (guest sudo stalls once the freezer has acted)
rr = os.environ.get('ROOTRUN_DIR')
if rr:
    w('Library/LaunchDaemons/com.macl.rootrun.plist', open(rr + '/com.macl.rootrun.plist', 'rb').read(), 0o644)
    w('Library/macl/rootrun.sh', open(rr + '/rootrun.sh', 'rb').read(), 0o755)
# bench2: relaunch WallpaperAgent once 25 s after login so a fresh boot paints the static image
wk = os.environ.get('WALLPAPERKICK_DIR')
if wk:
    w('Library/LaunchAgents/com.macl.wallpaperkick.plist', open(wk + '/com.macl.wallpaperkick.plist', 'rb').read(), 0o644)
    w('Library/macl/wallpaperkick.sh', open(wk + '/wallpaperkick.sh', 'rb').read(), 0o755)
pub = os.environ.get('PUBKEY_FILE')
if pub:
    w(f'Users/{user}/.ssh/authorized_keys', open(pub, 'rb').read(), 0o600)
print(rec['generateduid'][0])
