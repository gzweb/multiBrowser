// MultiBrowser v1 | Loopback SOCKS listeners. Existing groups and rules are untouched.
function multiBrowserRoutes(config) {
var multiBrowserSettings = __SETTINGS__;
  var options = multiBrowserSettings;
  var nodes = config.proxies || [];
  var result = config.listeners || [];
  var reserved = {};
  var slots = [];
  for (var i = 0; i < result.length; i++) {
    reserved[result[i].port] = 1;
  }
  for (var j = 0; j < nodes.length; j++) {
    var entry = nodes[j];
    if (!entry || typeof entry.name !== "string" || !entry.name ||
        /^(direct|reject|reject-drop|dns|pass|compatible)$/i.test(entry.type)) continue;
    var h = 7, k = 19;
    for (var n = 0; n < entry.name.length; n++) {
      h = (h * options.multiplier + entry.name.charCodeAt(n)) % 2147483647;
      k = (k * 131 + entry.name.charCodeAt(n)) % 2147483647;
    }
    var port = 21000 + h % 22000;
    reserved[port] = (reserved[port] || 0) + 1;
    var code = "mb-" + h + "-" + k;
    slots.push({name:code, type:"socks", listen:"127.0.0.1", port:port,
      udp:false, proxy:entry.name, users:[{username:code,password:options.key}]});
  }
  for (var m = 0; m < slots.length; m++) {
    if (reserved[slots[m].port] === 1) result.push(slots[m]);
  }
  config.listeners = result;
  return config;
}
