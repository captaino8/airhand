// Generate an AltStore / SideStore Source v2 manifest (`altstore-source.json`)
// pointing at the newly published GitHub Release IPA, preserving recent history if provided.
//
// Usage:
//   node .github/scripts/gen-altstore-source.mjs \
//     --repo captaino8/airhand \
//     --tag v0.5.0-rc.1 \
//     --version 0.5.0-rc.1 \
//     --build 42 \
//     --ipa dist/Airhand_0.5.0-rc.1_ios-unsigned.ipa \
//     --out dist/altstore-source.json \
//     [--existing old-altstore-source.json]

import { existsSync, readFileSync, statSync, writeFileSync } from "node:fs";

function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i += 1) {
    const k = argv[i];
    if (!k.startsWith("--")) continue;
    const key = k.slice(2);
    const val = argv[i + 1];
    if (val === undefined || val.startsWith("--")) {
      out[key] = "true";
    } else {
      out[key] = val;
      i += 1;
    }
  }
  return out;
}

const args = parseArgs(process.argv.slice(2));
const repo = (args.repo || "").trim();
const tag = (args.tag || "").trim();
const fullVersion = (args.version || tag.replace(/^v/, "")).trim();
const buildVersion = (args.build || "1").trim();
const ipaPath = (args.ipa || "").trim();
const outPath = (args.out || "altstore-source.json").trim();
const existingPath = (args.existing || "").trim();

if (!repo || !tag || !fullVersion || !ipaPath) {
  console.error("Usage: gen-altstore-source.mjs --repo owner/repo --tag vX.Y.Z --version X.Y.Z --build N --ipa path --out path");
  process.exit(1);
}

const baseMatch = /^(\d+\.\d+\.\d+)/.exec(fullVersion);
if (!baseMatch) {
  console.error(`Invalid version "${fullVersion}"`);
  process.exit(1);
}
const shortVersion = baseMatch[1];
const ipaFile = ipaPath.split("/").pop();
const ipaSize = statSync(ipaPath).size;
const owner = repo.split("/")[0] || "airhand";
const nowIso = new Date().toISOString().replace(/\.\d{3}Z$/, "Z");
const customBase = (args["base-url"] || "").trim().replace(/\/+$/, "");
const useCdn = args.cdn !== "false";
const cdnBase = customBase || `https://cdn.jsdelivr.net/gh/${repo}@altstore`;
const iconURL = customBase
  ? `${customBase}/AppIcon.png`
  : useCdn
    ? `${cdnBase}/AppIcon.png`
    : `https://raw.githubusercontent.com/${repo}/dev/ios/Airhand/Assets.xcassets/AppIcon.appiconset/AppIcon.png`;
const downloadURL = customBase
  ? `${customBase}/${encodeURIComponent(ipaFile)}`
  : useCdn
    ? `${cdnBase}/${encodeURIComponent(ipaFile)}`
    : `https://github.com/${repo}/releases/download/${encodeURIComponent(tag)}/${encodeURIComponent(ipaFile)}`;

const notesArg = (args.notes || "").trim();
const notesFile = (args["notes-file"] || "").trim();
const defaultNotes =
  `Airhand ${tag} (Build ${buildVersion})\n` +
  `• 集成上游 RIV v0.1.2 无损像素编码与 Mac↔Win Command/Ctrl 智能映射、VMware 扫描码与软光标修复\n` +
  `• 全面加固 iOS 交互：修复横屏左键拖拽防卡死、自由组合键盘横屏可滚动、侧边抽屉防误关、双指双击/三指手势冲突，新增远程文件重命名/排序/取消传输/相册直传与剪贴板双向自动同步\n` +
  `• 账号服务支持 HTTP Range 断点续传与 ETag 缓存、TLS 证书热重载、内置自托管更新镜像源\n` +
  `• IPv6 优先打洞稳定性增强、自动重连退避优化、Wi-Fi/5G 切网自动重连`;
const localizedDescription = notesFile && existsSync(notesFile)
  ? readFileSync(notesFile, "utf8").trim()
  : notesArg || defaultNotes;

const newEntry = {
  version: shortVersion,
  buildVersion: String(buildVersion),
  date: nowIso,
  localizedDescription,
  downloadURL,
  size: ipaSize,
  minOSVersion: "17.0",
};

let prevVersions = [];
if (existingPath && existsSync(existingPath)) {
  try {
    const prev = JSON.parse(readFileSync(existingPath, "utf8"));
    const prevApp = Array.isArray(prev?.apps)
      ? prev.apps.find((a) => a?.bundleIdentifier === "app.airhand.ios")
      : null;
    if (Array.isArray(prevApp?.versions)) {
      prevVersions = prevApp.versions.filter(
        (v) => !(v?.version === newEntry.version && String(v?.buildVersion ?? "") === newEntry.buildVersion),
      );
    }
  } catch (err) {
    console.warn(`Ignoring invalid existing AltSource (${existingPath}): ${err.message}`);
  }
}

const versions = [newEntry, ...prevVersions].slice(0, 10);

const manifest = {
  name: "Airhand",
  subtitle: "高速低延迟远程控制（同账号免密直连）",
  description:
    "Airhand 自托管定制版 iOS 订阅源。添加到 AltStore / SideStore 后即可一键安装、自动续签并接收后续版本更新。",
  identifier: "app.airhand.ios.source",
  iconURL,
  website: `https://github.com/${repo}`,
  tintColor: "#4C7DFF",
  featuredApps: ["app.airhand.ios"],
  apps: [
    {
      name: "Airhand",
      bundleIdentifier: "app.airhand.ios",
      developerName: owner,
      subtitle: "高速低延迟远程桌面与终端",
      localizedDescription:
        "支持同账号免协助码一键直连、竖屏/横屏自由切换与底部快捷栏、统一画质与远端分辨率切换、本机钥匙串 Face ID 锁屏解锁及远程终端。",
      iconURL,
      tintColor: "#4C7DFF",
      category: "utilities",
      versions,
      appPermissions: {
        entitlements: ["com.apple.security.application-groups"],
        privacy: {
          NSCameraUsageDescription: "仅在你扫码填写局域网地址时使用相机。",
          NSLocalNetworkUsageDescription:
            "Airhand 会尝试在局域网里和对方设备直连，画面和声音不再绕道服务器，延迟更低。",
          NSMicrophoneUsageDescription:
            "只在你打开“麦克风”时把声音转发给正在控制的电脑，供那里的会议软件和语音输入使用。",
          NSFaceIDUsageDescription:
            "用于验证机主身份，安全读取本机钥匙串中保存的远端电脑锁屏解锁密码。",
          NSPhotoLibraryAddUsageDescription:
            "用于把远端电脑传送过来的图片和视频保存到本机相册。",
        },
      },
    },
  ],
  news: [],
};

writeFileSync(outPath, JSON.stringify(manifest, null, 2) + "\n", "utf8");
console.log(`Generated ${outPath} (version=${shortVersion}, build=${buildVersion}, size=${ipaSize} bytes, totalVersions=${versions.length})`);
