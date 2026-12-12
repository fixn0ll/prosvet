module updater;

import config : APP_VERSION;
import http_client : httpGet;
import std.algorithm.searching : startsWith;
import std.conv : to;
import std.json : JSONType, parseJSON;
import std.string : split, strip;

private enum string ReleasesApiUrl = "https://api.github.com/repos/fixn0ll/prosvet/releases/latest";

struct UpdateInfo {
    bool checked;
    bool hasUpdate;
    string latestVersion;
    string htmlUrl;
}

/// Compares dotted semver strings (`"0.2.0"` > `"0.1.0"`).
int compareVersions(string a, string b) {
    auto cleanA = a.strip();
    auto cleanB = b.strip();
    if (cleanA.startsWith("v") || cleanA.startsWith("V")) cleanA = cleanA[1 .. $];
    if (cleanB.startsWith("v") || cleanB.startsWith("V")) cleanB = cleanB[1 .. $];

    auto pa = cleanA.split('.');
    auto pb = cleanB.split('.');
    size_t n = pa.length > pb.length ? pa.length : pb.length;

    foreach (i; 0 .. n) {
        int va = 0, vb = 0;
        if (i < pa.length) { try va = to!int(pa[i]); catch (Exception) {} }
        if (i < pb.length) { try vb = to!int(pb[i]); catch (Exception) {} }
        if (va != vb) return va < vb ? -1 : 1;
    }
    return 0;
}

UpdateInfo checkForUpdates() {
    UpdateInfo info;
    auto resp = httpGet(ReleasesApiUrl, 6000);
    if (!resp.ok()) return info;

    try {
        auto root = parseJSON(resp.body);
        if ("tag_name" in root && root["tag_name"].type == JSONType.string) {
            info.latestVersion = root["tag_name"].str.strip();
            info.checked = true;
            info.hasUpdate = compareVersions(APP_VERSION, info.latestVersion) < 0;
        }
        if ("html_url" in root && root["html_url"].type == JSONType.string) {
            info.htmlUrl = root["html_url"].str.strip();
        }
    } catch (Exception) {
    }
    return info;
}

unittest {
    assert(compareVersions("0.1.0", "0.2.0") < 0);
    assert(compareVersions("v0.1.0", "0.1.0") == 0);
    assert(compareVersions("1.0.0", "0.9.9") > 0);
}
