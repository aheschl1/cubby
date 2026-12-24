// Skyfall's own desktop, seen from the person's: a window that fills a
// workspace of its own, where they can watch and take over. See ../own-desktop.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';

const SKYFALL = `${GLib.get_home_dir()}/.local/bin/skyfall`;
// It is there as long as that desktop is.
const SIGN = Gio.File.new_for_path(`${GLib.get_user_runtime_dir()}/skyfall-desktop/id`);

export class OwnDesktop {
    // `changed` is called when the person takes over there, or gives it back.
    constructor(changed) {
        this._changed = changed;
        this._viewer = this._window = this._shown = null;
        this.isTaken = this._isWanted = false;
        this._createdId = global.display.connect('window-created', (_display, window) => {
            if (this._viewer && window.get_pid() === Number(this._viewer.get_identifier()))
                this._place(window);
        });
    }

    get isRunning() { return SIGN.query_exists(null); }
    get closeCommand() { return [SKYFALL, 'desktop', 'close']; }

    // Before it is on the screen, so that it never takes the keys from a
    // person who may be in the middle of a word.
    _place(window) {
        this._window = window;
        window.connect('unmanaged', () => { this._window = null; });
        const workspaces = global.workspace_manager;
        // Usually only the first monitor has workspaces: what is on another is always in view.
        window.move_to_monitor(global.display.get_primary_monitor());
        let last = workspaces.get_workspace_by_index(workspaces.n_workspaces - 1);
        if (last.active || last.list_windows().some(it => it !== window && !it.is_on_all_workspaces()))
            last = workspaces.append_new_workspace(false, global.get_current_time());
        window.change_workspace(last);
        window.maximize();
        if (this._isWanted)
            GLib.idle_add(GLib.PRIORITY_DEFAULT, () => { this._goThere(); return GLib.SOURCE_REMOVE; });
    }

    _goThere() {
        this._isWanted = false;
        if (this._window)
            Main.activateWindow(this._window);
    }

    // Skyfall begins to work there. Once for each such desktop: who closed the
    // window does not want it back with the next request.
    begin() {
        let id = null;
        try {
            id = new TextDecoder().decode(SIGN.load_contents(null)[1]);
        } catch {
            return;
        }
        if (id === this._shown)
            return;
        this._shown = id;
        this._open();
    }

    // The person wants to see it now.
    watch() {
        this._isWanted = true;
        if (this._window)
            this._goThere();
        else
            this._open();
    }

    _open() {
        if (this._viewer)
            return;
        const viewer = this._viewer = Gio.Subprocess.new([SKYFALL, 'desktop', 'watch'],
            Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_SILENCE);
        const lines = new Gio.DataInputStream({base_stream: viewer.get_stdout_pipe(), close_base_stream: true});
        const read = () => lines.read_line_async(GLib.PRIORITY_DEFAULT, null, (_lines, result) => {
            let line = null;
            try {
                [line] = lines.read_line_finish_utf8(result);
            } catch {
                // As if it had ended.
            }
            if (this._viewer !== viewer)
                return;
            if (line === null)
                this._viewer = null;
            this._take(line === 'taken');
            if (line !== null)
                read();
        });
        read();
    }

    _take(isTaken) {
        if (isTaken === this.isTaken)
            return;
        this.isTaken = isTaken;
        this._changed();
    }

    destroy() {
        global.display.disconnect(this._createdId);
        const viewer = this._viewer;
        this._viewer = null;
        this.isTaken = false;
        viewer?.send_signal(15);
    }
}
