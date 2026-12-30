package app.airhand.android.ui.phone

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.QrCode
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import app.airhand.android.AirhandApp
import app.airhand.android.R
import app.airhand.android.core.Code
import app.airhand.android.core.ServerState
import app.airhand.android.data.Lan
import app.airhand.android.data.Settings
import app.airhand.android.host.HostService
import app.airhand.android.host.HostState
import app.airhand.android.host.HostStatus
import app.airhand.android.ui.ConfirmDialog
import app.airhand.android.ui.EditTextDialog
import app.airhand.android.ui.SectionTitle
import app.airhand.android.ui.ToggleRow
import kotlinx.coroutines.launch

private enum class LanAction(val title: Int, val text: Int, val confirm: Int, val destructive: Boolean = false) {
    ENABLE(R.string.lan_enable, R.string.lan_enable_hint, R.string.turn_on),
    DISABLE(R.string.lan_disable, R.string.lan_disable_hint, R.string.turn_off, true),
    PAIRING(R.string.share_pairing_new, R.string.lan_new_pairing_hint, R.string.share_pairing_new),
    FORGET(R.string.share_forget_paired_title, R.string.lan_forget_hint, R.string.forget, true),
    KICK(R.string.lan_kick, R.string.lan_kick_hint, R.string.disconnect, true),
}

/** 局域网共享：和中转共用一份录屏，监听、配对、断开都是独立的。地址只来自正在运行的监听。 */
@Composable
internal fun LanSharing(settings: Settings, host: HostStatus, snackbar: SnackbarHostState) {
    val ctx = LocalContext.current
    val app = AirhandApp.instance
    val scope = rememberCoroutineScope()
    val pairing by app.lan.pairing.collectAsState()
    val status = host.lan?.takeIf { host.running && settings.lanEnabled }
    val state = status?.server
    val addresses = status?.takeIf { state == ServerState.Connected }?.addresses.orEmpty()
    val paired = pairing?.paired?.size ?: 0
    // 监听换了（开关、端口）：之前打开的对话框说的已经不是现在的情况
    var action by remember(settings.lanEnabled, host.running, status?.generation) { mutableStateOf<LanAction?>(null) }
    var editingPort by remember { mutableStateOf(false) }
    var showingQr by remember(status?.generation, addresses) { mutableStateOf<String?>(null) }

    fun copy(value: String) {
        app.clipboard.write(value)
        scope.launch { snackbar.showSnackbar(ctx.getString(R.string.copied)) }
    }

    SectionTitle(stringResource(R.string.lan_sharing))
    Card(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp),
        shape = RoundedCornerShape(20.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
    ) {
        ToggleRow(
            title = stringResource(R.string.lan_direct),
            desc = stringResource(when {
                !settings.lanEnabled -> R.string.lan_sharing_hint
                status == null -> R.string.lan_ready
                state is ServerState.Disconnected -> R.string.lan_no_address
                state != ServerState.Connected -> R.string.lan_starting
                else -> R.string.lan_address_hint
            }),
            checked = settings.lanEnabled,
            warning = state is ServerState.Disconnected,
        ) { action = if (it) LanAction.ENABLE else LanAction.DISABLE }
        for (address in addresses) {
            Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(address, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
                IconButton(onClick = { copy(address) }) {
                    Icon(Icons.Outlined.ContentCopy, stringResource(R.string.lan_copy_address))
                }
                IconButton(onClick = { showingQr = address }) {
                    Icon(Icons.Outlined.QrCode, stringResource(R.string.lan_qr))
                }
            }
        }
        TextButton(onClick = { editingPort = true }, modifier = Modifier.padding(horizontal = 4.dp)) {
            Text(stringResource(R.string.lan_port_value, settings.lanPort))
        }
    }

    if (status != null) {
        PairingCard(
            code = pairing?.code?.takeIf { it.isNotEmpty() },
            locked = pairing?.locked == true,
            paired = paired,
            onCopy = { pairing?.code?.let { copy(Code.format(it)) } },
            onNewCode = { action = LanAction.PAIRING },
            onForget = { action = LanAction.FORGET },
            title = R.string.lan_pairing,
            description = R.string.lan_pairing_hint,
        )
        if (status.viewers.isNotEmpty()) {
            ViewersCard(status.viewers, R.string.lan_kick, Modifier.padding(top = 12.dp)) { action = LanAction.KICK }
        }
    } else if (paired > 0) {
        // 没在共享时也能忘掉
        TextButton(onClick = { action = LanAction.FORGET }, modifier = Modifier.padding(horizontal = 20.dp)) {
            Text(pluralStringResource(R.plurals.share_forget_paired, paired, paired), color = MaterialTheme.colorScheme.error)
        }
    }

    showingQr?.let { LanQrDialog(it) { showingQr = null } }
    if (editingPort) {
        val invalid = stringResource(R.string.lan_port_invalid)
        EditTextDialog(
            title = stringResource(R.string.lan_port),
            initial = settings.lanPort.toString(),
            keyboardType = KeyboardType.Number,
            validate = { if (Lan.port(it.trim()) == null) invalid else null },
            supporting = stringResource(if (status != null) R.string.lan_port_live else R.string.lan_port_hint),
            onDismiss = { editingPort = false },
            onSave = { text ->
                editingPort = false
                Lan.port(text.trim())?.let { port -> app.updateSettings { it.copy(lanPort = port) } }
            },
        )
    }
    action?.let { a ->
        ConfirmDialog(
            title = stringResource(a.title),
            text = stringResource(when {
                a == LanAction.ENABLE && host.running -> R.string.lan_enable_live
                a == LanAction.DISABLE && host.running -> R.string.lan_disable_live
                else -> a.text
            }),
            confirm = stringResource(a.confirm),
            destructive = a.destructive,
            onDismiss = { action = null },
            onConfirm = {
                action = null
                // 确认的是显示时的那个监听
                if (HostState.value.lan?.generation != host.lan?.generation) return@ConfirmDialog
                when (a) {
                    LanAction.ENABLE, LanAction.DISABLE -> app.updateSettings { it.copy(lanEnabled = a == LanAction.ENABLE) }
                    LanAction.PAIRING -> HostService.newLanPairingCode()
                    LanAction.FORGET -> app.forgetLanPaired()
                    LanAction.KICK -> HostService.kickAll(lan = true)
                }
            },
        )
    }
}
