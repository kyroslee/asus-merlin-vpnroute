<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:v="urn:schemas-microsoft-com:vml">
<!--
  webui.asp - Domain VPN Routing (editable page, milestone M4)

  Reads settings via <% get_custom_settings(); %>, lets the user edit the 7 GUI
  scalars + the domain list, and applies them through the official Addons flow:
  amng_custom (JSON) -> start_apply.htm -> notify_rc restart_vpnroute ->
  /jffs/scripts/service-event -> vpnroute service_event -> control.sh apply.

  The domain textarea uses an OPTIMISTIC LOCK: it submits the md5 of domains.txt
  it started from; control.sh refuses to overwrite if the file changed underneath
  (SSH edit) and flags a conflict the page shows.

  The page is copied verbatim to /www/user/userX.asp; it resolves its own
  filename at runtime in JS (no server-side substitution -> md5 idempotency).

  VPNROUTE_WEBUI_PAGE  (unique marker: mount-ui.sh finds/cleans our page by this)
-->
<head>
<meta http-equiv="X-UA-Compatible" content="IE=Edge"/>
<meta http-equiv="Content-Type" content="text/html; charset=utf-8"/>
<meta HTTP-EQUIV="Pragma" CONTENT="no-cache"/>
<meta HTTP-EQUIV="Expires" CONTENT="-1"/>
<link rel="shortcut icon" href="images/favicon.png"/>
<link rel="icon" href="images/favicon.png"/>
<title>ASUS Wireless Router <#Web_Title#> - Domain VPN Routing</title>
<link rel="stylesheet" type="text/css" href="index_style.css"/>
<link rel="stylesheet" type="text/css" href="form_style.css"/>
<!-- Script set/order matched to stock ASUS pages: httpApi before state.js,
     show_menu lives in state.js (no tmmenu.js needed). -->
<script language="JavaScript" type="text/javascript" src="/js/jquery.js"></script>
<script language="JavaScript" type="text/javascript" src="/js/httpApi.js"></script>
<script language="JavaScript" type="text/javascript" src="/state.js"></script>
<script language="JavaScript" type="text/javascript" src="/general.js"></script>
<script language="JavaScript" type="text/javascript" src="/popup.js"></script>
<script language="JavaScript" type="text/javascript" src="/help.js"></script>
<script language="JavaScript" type="text/javascript" src="/validator.js"></script>
<script language="JavaScript" type="text/javascript" src="/client_function.js"></script>
<style>
.vr-status-table td { padding: 6px 10px; }
.vr-ok      { color: #93e04d; font-weight: bold; }
.vr-bad     { color: #ff8c8c; font-weight: bold; }
.vr-muted   { color: #a0a0a0; }
.vr-pre     { white-space: pre-wrap; font-family: monospace; }
.vr-input   { width: 200px; }
.vr-textarea{ width: 96%; height: 220px; font-family: monospace; font-size: 12px;
              white-space: pre; overflow: auto; }
.vr-warn    { color: #ffd35c; background: #5a4a1a; border: 1px solid #b8912f;
              padding: 8px 10px; margin: 8px 0; border-radius: 3px; }
</style>
<script>
// Settings snapshot from the addon store (all addons' keys). We modify only our
// vpnroute_* keys and stringify the WHOLE object back so other addons survive.
var custom_settings = <% get_custom_settings(); %>;

// NOTE: do NOT call jQuery.noConflict() - the entire ASUS framework relies on
// the global `$` (state.js $.inArray, httpApi.js $.ajax, show_menu/show_banner).

// Resolve this page's own filename at runtime -> file stays byte-identical to
// source so am_get_webui_page remains idempotent (no leaked userX.asp slots).
var current_page = window.location.pathname.split('/').pop();
var next_page = current_page;

var domainsBaseMd5 = "";   // optimistic-lock baseline (md5 of domains.txt at load)
var domainsLoaded  = false;

// Read a vpnroute_* setting with a default when unset/empty.
function gv(key, def) {
    var v = custom_settings[key];
    return (v === undefined || v === null || v === "") ? def : v;
}

// UTF-8 safe base64 (comments in the domain list may be non-ASCII).
function b64EncodeUnicode(str) {
    return btoa(unescape(encodeURIComponent(str)));
}

function initial() {
    document.form.current_page.value = current_page;
    document.form.next_page.value = current_page;
    show_menu();

    document.getElementById('vr_in_enabled').value = gv('vpnroute_enabled', '1');
    document.getElementById('vr_in_vpnif').value   = gv('vpnroute_vpnif', 'tun12');
    // srcif is stored comma-separated (get_custom_settings truncates at spaces);
    // show it space-separated for readability.
    document.getElementById('vr_in_srcif').value   = gv('vpnroute_srcif', 'br0').replace(/,/g, ' ');
    document.getElementById('vr_in_refresh').value = gv('vpnroute_refreshmin', '3');
    document.getElementById('vr_in_tableid').value = gv('vpnroute_tableid', '300');
    document.getElementById('vr_in_fwmark').value  = gv('vpnroute_fwmark', '0x55');
    document.getElementById('vr_in_dns').value     = gv('vpnroute_dns_server', '127.0.0.1');

    loadDomains();
    refreshStatus();
    setInterval(refreshStatus, 5000);
}

// Load the domain list ONCE (its own fetch, not the 5s loop) so the refresh never
// clobbers in-progress edits. Served as JSON with a base64 payload because ASUS
// httpd redirects .txt requests to a login page; .json is served fine. The md5
// loaded here is the optimistic-lock baseline sent back on Apply.
function loadDomains() {
    $.ajax({
        url: '/user/vpnroute_domains.json?t=' + new Date().getTime(),
        dataType: 'json',
        cache: false,
        success: function(d) {
            try {
                document.getElementById('vr_in_domains').value =
                    d.b64 ? decodeURIComponent(escape(atob(d.b64))) : '';
            } catch (e) {
                document.getElementById('vr_in_domains').value = '# failed to decode domain list';
            }
            if (d.md5) domainsBaseMd5 = d.md5;
            domainsLoaded = true;
        },
        error: function() {
            document.getElementById('vr_in_domains').value =
                '# domain list not published yet - click Apply once to publish it.';
        }
    });
}

function refreshStatus() {
    $.ajax({
        // Absolute /user/ path: /www/user is served under the /user/ URL prefix,
        // while this page itself is served at root (/userX.asp).
        url: '/user/vpnroute_status.json?t=' + new Date().getTime(),
        dataType: 'json',
        cache: false,
        success: function(d) { render(d); },
        error: function() {
            document.getElementById('vr_conn').innerHTML =
                '<span class="vr-muted">status.json not available yet - click Apply.</span>';
        }
    });
}

function yn(v, goodText, badText) {
    return v
        ? '<span class="vr-ok">' + (goodText || 'Yes') + '</span>'
        : '<span class="vr-bad">' + (badText || 'No') + '</span>';
}

function render(d) {
    document.getElementById('vr_conn').innerHTML = '';
    document.getElementById('vr_enabled').innerHTML = yn(d.enabled == 1, 'Enabled', 'Disabled');
    document.getElementById('vr_vpnif').innerHTML   =
        (d.vpnif || '-') + ' ' + yn(d.vpnif_up, '(UP)', '(down)');
    document.getElementById('vr_ipcount').innerHTML =
        (d.ipset_count > 0)
            ? '<span class="vr-ok">' + d.ipset_count + '</span>'
            : '<span class="vr-bad">0</span>';
    document.getElementById('vr_cron').innerHTML = yn(d.cron_present, 'Present', 'Missing');
    document.getElementById('vr_last').innerHTML =
        d.last_update || '<span class="vr-muted">never</span>';
    document.getElementById('vr_version').innerHTML = d.version || '-';

    // Show/clear the de-sync conflict banner.
    document.getElementById('vr_conflict').style.display =
        (d.domains_conflict == 1) ? '' : 'none';
}

function validateForm() {
    var vpnif = document.getElementById('vr_in_vpnif').value;
    if (!/^[A-Za-z0-9._-]+$/.test(vpnif)) { alert('Invalid VPN interface name (e.g. tun12).'); return false; }

    var srcif = document.getElementById('vr_in_srcif').value;
    if (!/^[A-Za-z0-9._, -]+$/.test(srcif)) { alert('Invalid source interface(s), e.g. "br0 tun22".'); return false; }

    var rm = document.getElementById('vr_in_refresh').value;
    if (!/^\d+$/.test(rm) || (rm * 1) < 1 || (rm * 1) > 59) { alert('Refresh interval must be 1-59 minutes.'); return false; }

    var tid = document.getElementById('vr_in_tableid').value;
    if (!/^\d+$/.test(tid)) { alert('Routing table ID must be numeric.'); return false; }

    var fw = document.getElementById('vr_in_fwmark').value;
    if (!/^(0x[0-9A-Fa-f]+|\d+)$/.test(fw)) { alert('Firewall mark must be hex (0x..) or decimal.'); return false; }

    var dns = document.getElementById('vr_in_dns').value;
    if (!/^(\d{1,3}\.){3}\d{1,3}$/.test(dns)) { alert('DNS server must be an IPv4 address.'); return false; }

    return true;
}

function applySettings() {
    if (!validateForm()) return;

    // Modify only our keys; keep every other addon's key intact.
    custom_settings.vpnroute_enabled    = document.getElementById('vr_in_enabled').value;
    custom_settings.vpnroute_vpnif      = document.getElementById('vr_in_vpnif').value;
    // Store srcif comma-separated with no spaces: the firmware's get_custom_settings()
    // truncates space-containing values at the first space on read-back, which would
    // silently drop every interface after the first.
    custom_settings.vpnroute_srcif      =
        document.getElementById('vr_in_srcif').value.trim().replace(/[,\s]+/g, ',');
    custom_settings.vpnroute_refreshmin = document.getElementById('vr_in_refresh').value;
    custom_settings.vpnroute_tableid    = document.getElementById('vr_in_tableid').value;
    custom_settings.vpnroute_fwmark     = document.getElementById('vr_in_fwmark').value;
    custom_settings.vpnroute_dns_server = document.getElementById('vr_in_dns').value;

    // Domain list: base64 blob + the md5 we started from (optimistic lock).
    // Only submit the list if it actually loaded, so a failed fetch can never
    // overwrite domains.txt with placeholder/error text (empty b64 = no edit).
    if (domainsLoaded) {
        custom_settings.vpnroute_domains_b64      =
            b64EncodeUnicode(document.getElementById('vr_in_domains').value);
        custom_settings.vpnroute_domains_base_md5 = domainsBaseMd5;
    } else {
        custom_settings.vpnroute_domains_b64      = "";
        custom_settings.vpnroute_domains_base_md5 = "";
    }

    document.getElementById('amng_custom').value = JSON.stringify(custom_settings);
    document.form.action_mode.value   = 'apply';
    document.form.action_script.value = 'restart_vpnroute';
    document.form.action_wait.value   = '10';

    if (typeof showLoading == 'function') showLoading(10);
    document.form.submit();
    // Reload after the wait to refresh status + reset the lock baseline.
    setTimeout(function() { location.reload(); }, 12000);
}
</script>
</head>

<body onload="initial();" onunload="return unload_body();" class="bg">
<div id="TopBanner"></div>
<div id="Loading" class="popup_bg"></div>
<iframe name="hidden_frame" id="hidden_frame" src="about:blank" width="0" height="0" frameborder="0"></iframe>

<form method="post" name="form" id="ruleForm" action="/start_apply.htm" target="hidden_frame">
<input type="hidden" name="current_page" value=""/>
<input type="hidden" name="next_page" value=""/>
<input type="hidden" name="group_id" value=""/>
<input type="hidden" name="modified" value="0"/>
<input type="hidden" name="action_mode" value=""/>
<input type="hidden" name="action_script" value=""/>
<input type="hidden" name="action_wait" value=""/>
<input type="hidden" name="first_time" value=""/>
<input type="hidden" name="preferred_lang" id="preferred_lang" value="<% nvram_get("preferred_lang"); %>"/>
<input type="hidden" name="firmver" value="<% nvram_get("firmver"); %>"/>
<!-- Official settings channel: httpd persists this JSON into custom_settings.txt -->
<input type="hidden" name="amng_custom" id="amng_custom" value=""/>

<table class="content" align="center" cellpadding="0" cellspacing="0">
  <tr>
    <td width="17">&nbsp;</td>
    <td valign="top" width="202">
      <div id="mainMenu"></div>
      <div id="subMenu"></div>
    </td>
    <td valign="top">
      <div id="tabMenu" class="submenuBlock"></div>

      <table width="98%" border="0" align="left" cellpadding="0" cellspacing="0">
        <tr>
          <td valign="top">
            <table width="760px" border="0" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTitle" id="FormTitle">
              <tr>
                <td bgcolor="#4D595D" valign="top">
                  <div>&nbsp;</div>
                  <div class="formfonttitle">Domain VPN Routing</div>
                  <div style="margin:10px 0 10px 5px;" class="splitLine"></div>
                  <div class="formfontdesc">
                    Route only selected domains (e.g. ChatGPT / Claude) through a VPN client,
                    while all other traffic keeps its normal connection. Edit the settings and
                    domain list below, then click <b>Apply</b>.
                  </div>

                  <!-- Live status (read-only) -->
                  <div class="formfontdesc" style="margin-top:10px;"><b>Status</b></div>
                  <div id="vr_conn" style="margin:4px 0 4px 5px;"></div>
                  <table width="99%" border="1" align="center" cellpadding="4" cellspacing="0"
                         bordercolor="#6b8fa3" class="FormTable vr-status-table">
                    <tr><th width="40%">Routing</th><td id="vr_enabled">-</td></tr>
                    <tr><th>VPN client</th><td id="vr_vpnif">-</td></tr>
                    <tr><th>IPs collected</th><td id="vr_ipcount">-</td></tr>
                    <tr><th>Cron (auto refresh)</th><td id="vr_cron">-</td></tr>
                    <tr><th>Last refresh</th><td id="vr_last">-</td></tr>
                    <tr><th>Addon version</th><td id="vr_version">-</td></tr>
                  </table>

                  <!-- Editable settings -->
                  <div class="formfontdesc" style="margin-top:14px;"><b>Settings</b></div>
                  <table width="99%" border="1" align="center" cellpadding="4" cellspacing="0"
                         bordercolor="#6b8fa3" class="FormTable vr-status-table">
                    <tr>
                      <th width="40%">Routing</th>
                      <td>
                        <select id="vr_in_enabled" class="input_option">
                          <option value="1">Enabled</option>
                          <option value="0">Disabled</option>
                        </select>
                      </td>
                    </tr>
                    <tr>
                      <th>VPN client interface</th>
                      <td><input type="text" id="vr_in_vpnif" class="input_15_table vr-input" maxlength="16" autocorrect="off" autocapitalize="off"/>
                          <span class="vr-muted">e.g. tun12 (OpenVPN) / wgc1 (WireGuard)</span></td>
                    </tr>
                    <tr>
                      <th>Source interface(s)</th>
                      <td><input type="text" id="vr_in_srcif" class="input_25_table vr-input" maxlength="64" autocorrect="off" autocapitalize="off"/>
                          <span class="vr-muted">LAN side, e.g. br0</span></td>
                    </tr>
                    <tr>
                      <th>Refresh interval (min)</th>
                      <td><input type="text" id="vr_in_refresh" class="input_6_table" maxlength="2"/> <span class="vr-muted">1-59</span></td>
                    </tr>
                    <tr>
                      <th>DNS server</th>
                      <td><input type="text" id="vr_in_dns" class="input_15_table vr-input" maxlength="15"/>
                          <span class="vr-muted">resolver used to collect IPs (default 127.0.0.1)</span></td>
                    </tr>
                    <tr>
                      <th>Routing table ID <span class="vr-muted">(advanced)</span></th>
                      <td><input type="text" id="vr_in_tableid" class="input_6_table" maxlength="5"/></td>
                    </tr>
                    <tr>
                      <th>Firewall mark <span class="vr-muted">(advanced)</span></th>
                      <td><input type="text" id="vr_in_fwmark" class="input_12_table" maxlength="12"/> <span class="vr-muted">hex, e.g. 0x55</span></td>
                    </tr>
                  </table>

                  <!-- Domain list editor -->
                  <div class="formfontdesc" style="margin-top:14px;"><b>Domain list</b>
                    <span class="vr-muted">one domain per line; lines starting with # are comments</span>
                  </div>
                  <div id="vr_conflict" class="vr-warn" style="display:none;">
                    &#9888; domains.txt was changed outside the WebUI since this page loaded, so
                    your last edit was <b>not</b> saved. Reload the page to see the current list,
                    then re-apply your changes.
                  </div>
                  <textarea id="vr_in_domains" class="vr-textarea" spellcheck="false" autocorrect="off" autocapitalize="off" wrap="off"></textarea>

                  <!-- Apply -->
                  <div style="margin-top:14px; text-align:center;">
                    <input class="button_gen" type="button" value="Apply" onclick="applySettings();"/>
                  </div>

                  <div class="formfontdesc vr-muted" style="margin-top:12px;">
                    Equivalent from SSH:
                    <span class="vr-pre">/jffs/addons/vpnroute/vpnroute apply</span>
                  </div>

                </td>
              </tr>
            </table>
          </td>
        </tr>
      </table>

    </td>
    <td width="10" align="center" valign="top"></td>
  </tr>
</table>
</form>

<div id="footer"></div>
</body>
</html>
