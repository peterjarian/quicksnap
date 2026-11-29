// Direct links to the newest downloads, looked up when the site is built.
//
// macOS and Windows are released separately (macos-vX.Y.Z and windows-vX.Y.Z tags, see
// .github/workflows/release-*.yml). GitHub's releases/latest/download/<file> only follows the one
// release marked as latest, which is always macOS, so the Windows installers need their release's
// own tag. Each stable release redeploys the site (deploy-marketing.yml), so these stay current.
// If GitHub can't be reached, the links fall back to pages that still lead to the downloads.

export const repo = "https://github.com/peterjarian/quicksnap";

export interface Downloads {
  mac: { url: string; version?: string };
  windows: { x64: string; arm64: string; version?: string };
}

interface Release {
  tag_name: string;
  draft: boolean;
  prerelease: boolean;
  assets: { name: string; browser_download_url: string }[];
}

const fallback: Downloads = {
  mac: { url: `${repo}/releases/latest/download/QuickSnap.dmg` },
  windows: {
    x64: `${repo}/releases?q=windows-v&expanded=true`,
    arm64: `${repo}/releases?q=windows-v&expanded=true`,
  },
};

function compare(a: number[], b: number[]) {
  const i = a.findIndex((n, i) => n !== b[i]);
  return i < 0 ? 0 : a[i] - b[i];
}

/** The newest stable release whose tag is `<platform>-vX.Y.Z`. */
function newest(releases: Release[], platform: string) {
  const tag = new RegExp(`^${platform}-v(\\d+)\\.(\\d+)\\.(\\d+)$`);
  let best: { release: Release; version: number[] } | undefined;
  for (const release of releases) {
    const m = !release.draft && !release.prerelease && tag.exec(release.tag_name);
    if (!m) continue;
    const version = m.slice(1).map(Number);
    if (!best || compare(version, best.version) > 0) best = { release, version };
  }
  if (!best) return undefined;
  const asset = (name: string) => best!.release.assets.find((a) => a.name === name)?.browser_download_url;
  return { version: best.version.join("."), asset };
}

let cached: Promise<Downloads> | undefined;

export function downloads(): Promise<Downloads> {
  cached ??= lookUp();
  return cached;
}

async function lookUp(): Promise<Downloads> {
  try {
    const headers: Record<string, string> = { Accept: "application/vnd.github+json", "User-Agent": "quicksnap-marketing" };
    if (process.env.GITHUB_TOKEN) headers.Authorization = `Bearer ${process.env.GITHUB_TOKEN}`;
    const response = await fetch("https://api.github.com/repos/peterjarian/quicksnap/releases?per_page=50", { headers });
    if (!response.ok) throw new Error(`GitHub answered ${response.status}`);
    const releases = (await response.json()) as Release[];

    const mac = newest(releases, "macos");
    const windows = newest(releases, "windows");
    const result: Downloads = {
      mac: { url: mac?.asset("QuickSnap.dmg") ?? fallback.mac.url, version: mac?.version },
      windows: {
        x64: windows?.asset("QuickSnap-Setup-x64.exe") ?? fallback.windows.x64,
        arm64: windows?.asset("QuickSnap-Setup-arm64.exe") ?? windows?.asset("QuickSnap-Setup-x64.exe") ?? fallback.windows.arm64,
        version: windows?.version,
      },
    };
    console.log(`Downloads: macOS ${result.mac.version ?? "(fallback)"}, Windows ${result.windows.version ?? "(fallback)"}`);
    return result;
  } catch (error) {
    console.warn(`Couldn't look up the latest releases, so the download links go to release pages: ${error}`);
    return fallback;
  }
}
