//! chat_transport 使用的 libcurl 公共 ABI（curl/curl.h、curl/easy.h）。
//! Windows 的 long 只有 32 位，curl_off_t 在支持的桌面平台均为 64 位。
pub const CURL = opaque {};
const Slist = opaque {};
pub const curl_off_t = i64;
pub const CURLoption = c_int;
const CURLcode = c_int;

pub extern fn curl_global_init(flags: c_long) CURLcode;
pub extern fn curl_global_cleanup() void;
pub extern fn curl_slist_append(list: ?*Slist, value: [*:0]const u8) ?*Slist;
pub extern fn curl_slist_free_all(list: ?*Slist) void;
pub extern fn curl_easy_init() ?*CURL;
pub extern fn curl_easy_cleanup(handle: *CURL) void;
pub extern fn curl_easy_setopt(handle: *CURL, option: CURLoption, ...) CURLcode;
pub extern fn curl_easy_getinfo(handle: *CURL, info: c_int, ...) CURLcode;
pub extern fn curl_easy_perform(handle: *CURL) CURLcode;

pub const CURL_GLOBAL_DEFAULT = 3;
pub const CURLINFO_RESPONSE_CODE = 0x200002;

pub const CURLE_OK = 0;
pub const CURLE_WRITE_ERROR = 23;
pub const CURLE_OPERATION_TIMEDOUT = 28;
pub const CURLE_SSL_CONNECT_ERROR = 35;
pub const CURLE_PEER_FAILED_VERIFICATION = 60;
pub const CURLE_SSL_CACERT_BADFILE = 77;

// CURLOPT 的类型基数决定 curl_easy_setopt 可变参数的 ABI。
const object = 10000;
const function = 20000;
const offset = 30000;
pub const CURLOPT_WRITEDATA = object + 1;
pub const CURLOPT_URL = object + 2;
pub const CURLOPT_PROXY = object + 4;
pub const CURLOPT_WRITEFUNCTION = function + 11;
pub const CURLOPT_TIMEOUT = 13;
pub const CURLOPT_POSTFIELDS = object + 15;
pub const CURLOPT_USERAGENT = object + 18;
pub const CURLOPT_HTTPHEADER = object + 23;
pub const CURLOPT_NOPROGRESS = 43;
pub const CURLOPT_FOLLOWLOCATION = 52;
pub const CURLOPT_XFERINFODATA = object + 57;
pub const CURLOPT_CONNECTTIMEOUT = 78;
pub const CURLOPT_NOSIGNAL = 99;
pub const CURLOPT_POSTFIELDSIZE_LARGE = offset + 120;
pub const CURLOPT_XFERINFOFUNCTION = function + 219;
pub const CURLOPT_DISALLOW_USERNAME_IN_URL = 278;
