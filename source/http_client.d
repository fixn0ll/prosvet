module http_client;

import core.sys.windows.windef : BOOL, DWORD, WORD;
import std.conv : to;
import std.string : indexOf, startsWith;
import std.utf : toUTF16z;

private {
    alias HINTERNET = void*;
    enum DWORD WINHTTP_ACCESS_TYPE_DEFAULT_PROXY = 0;
    enum DWORD WINHTTP_FLAG_SECURE = 0x00800000;
    enum DWORD WINHTTP_QUERY_STATUS_CODE = 19;
    enum DWORD WINHTTP_QUERY_FLAG_NUMBER = 0x20000000;

    extern (Windows) {
        HINTERNET WinHttpOpen(const(wchar)* agent, DWORD accessType, const(wchar)* proxy, const(wchar)* bypass, DWORD flags);
        HINTERNET WinHttpConnect(HINTERNET hSession, const(wchar)* serverName, WORD serverPort, DWORD reserved);
        HINTERNET WinHttpOpenRequest(HINTERNET hConnect, const(wchar)* verb, const(wchar)* objectName,
                                     const(wchar)* ver, const(wchar)* referrer, const(wchar)** acceptTypes, DWORD flags);
        BOOL WinHttpSetTimeouts(HINTERNET hInternet, int resolveTimeout, int connectTimeout, int sendTimeout, int receiveTimeout);
        BOOL WinHttpAddRequestHeaders(HINTERNET hRequest, const(wchar)* headers, DWORD headersLength, DWORD modifiers);
        BOOL WinHttpSendRequest(HINTERNET hRequest, const(wchar)* headers, DWORD headersLength,
                                void* optional, DWORD optionalLength, DWORD totalLength, size_t context);
        BOOL WinHttpReceiveResponse(HINTERNET hRequest, void* reserved);
        BOOL WinHttpQueryHeaders(HINTERNET hRequest, DWORD infoLevel, const(wchar)* name, void* buffer, DWORD* bufferLength, DWORD* index);
        BOOL WinHttpQueryDataAvailable(HINTERNET hRequest, DWORD* bytesAvailable);
        BOOL WinHttpReadData(HINTERNET hRequest, void* buffer, DWORD bytesToRead, DWORD* bytesRead);
        BOOL WinHttpCloseHandle(HINTERNET hInternet);
    }

    struct ParsedUrl {
        bool https;
        string host;
        ushort port;
        string path;
        bool valid;
    }

    ParsedUrl parseUrl(string url) {
        ParsedUrl p;
        string rest = url;
        if (rest.startsWith("https://")) {
            p.https = true;
            p.port = 443;
            rest = rest[8 .. $];
        } else if (rest.startsWith("http://")) {
            p.https = false;
            p.port = 80;
            rest = rest[7 .. $];
        } else {
            return p;
        }

        auto slashIdx = rest.indexOf('/');
        string hostPort = slashIdx >= 0 ? rest[0 .. slashIdx] : rest;
        p.path = slashIdx >= 0 ? rest[slashIdx .. $] : "/";

        auto colonIdx = hostPort.indexOf(':');
        if (colonIdx >= 0) {
            p.host = hostPort[0 .. colonIdx];
            try {
                p.port = to!ushort(hostPort[colonIdx + 1 .. $]);
            } catch (Exception) {
                return p;
            }
        } else {
            p.host = hostPort;
        }

        p.valid = p.host.length > 0;
        return p;
    }
}

struct HttpResponse {
    int statusCode = 0;
    string body;

    bool ok() const nothrow @nogc {
        return statusCode >= 200 && statusCode < 300;
    }
}

HttpResponse httpRequest(string method, string url, string jsonBody, string bearerToken = "", int timeoutMs = 20000) {
    HttpResponse res;
    auto u = parseUrl(url);
    if (!u.valid) return res;

    HINTERNET hSession = WinHttpOpen("Prosvet/0.1"w.ptr, WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, null, null, 0);
    if (hSession is null) return res;
    scope (exit) WinHttpCloseHandle(hSession);

    WinHttpSetTimeouts(hSession, 3000, 3000, timeoutMs, timeoutMs);

    HINTERNET hConnect = WinHttpConnect(hSession, toUTF16z(u.host), u.port, 0);
    if (hConnect is null) return res;
    scope (exit) WinHttpCloseHandle(hConnect);

    DWORD flags = u.https ? WINHTTP_FLAG_SECURE : 0;
    HINTERNET hRequest = WinHttpOpenRequest(hConnect, toUTF16z(method), toUTF16z(u.path), null, null, null, flags);
    if (hRequest is null) return res;
    scope (exit) WinHttpCloseHandle(hRequest);

    string headers = "Content-Type: application/json; charset=utf-8\r\n";
    if (bearerToken.length > 0) {
        headers ~= "Authorization: Bearer " ~ bearerToken ~ "\r\n";
    }
    auto wHeaders = toUTF16z(headers);

    void* bodyPtr = jsonBody.length > 0 ? cast(void*) jsonBody.ptr : null;
    DWORD bodyLen = cast(DWORD) jsonBody.length;

    if (!WinHttpSendRequest(hRequest, wHeaders, cast(DWORD) -1, bodyPtr, bodyLen, bodyLen, 0)) {
        return res;
    }
    if (!WinHttpReceiveResponse(hRequest, null)) {
        return res;
    }

    DWORD status = 0;
    DWORD statusSize = DWORD.sizeof;
    if (WinHttpQueryHeaders(hRequest, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, null, &status, &statusSize, null)) {
        res.statusCode = cast(int) status;
    }

    ubyte[] buf;
    while (true) {
        DWORD avail = 0;
        if (!WinHttpQueryDataAvailable(hRequest, &avail) || avail == 0) break;
        auto chunk = new ubyte[avail];
        DWORD readBytes = 0;
        if (!WinHttpReadData(hRequest, chunk.ptr, avail, &readBytes) || readBytes == 0) break;
        buf ~= chunk[0 .. readBytes];
    }
    res.body = cast(string) buf;
    return res;
}

HttpResponse httpGet(string url, int timeoutMs = 2000) {
    return httpRequest("GET", url, "", "", timeoutMs);
}

HttpResponse httpPostJson(string url, string jsonBody, string bearerToken = "", int timeoutMs = 30000) {
    return httpRequest("POST", url, jsonBody, bearerToken, timeoutMs);
}

unittest {
    auto u = parseUrl("http://127.0.0.1:18432/v1/chat/completions");
    assert(u.valid && !u.https && u.host == "127.0.0.1" && u.port == 18432 && u.path == "/v1/chat/completions");
}
