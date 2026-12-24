// Skyfall's own workspace: a hidden desktop on which it works, seen from the
// person's in a window that fills a workspace. There they can watch and take
// over. See ../own-desktop.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import St from 'gi://St';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';

const SKYFALL = `${GLib.get_home_dir()}/.local/bin/skyfall`;
// It is there as long as that desktop is.
const SIGN = Gio.File.new_for_path(`${GLib.get_user_runtime_dir()}/skyfall-desktop/id`);
// The bar of the window, and the most that is worth the work of drawing it.
const HEADER = 48, MOST = [1920, 1200];

// Kept while the screen is locked, when extensions are off.
let shown = null, wasOpen = false;

export class OwnDesktop {
    // `changed` is called when the person takes over there, gives it back,
    // goes there or leaves; `failed` with why it can't be shown.
    constructor(changed, failed) {
        this._changed = changed;
        this._failed = failed;
        this._viewer = this._window = this._from = null;
        this.isTaken = this._isWanted = false;
        this._isWorking = false;
        this._createdId = global.display.connect('window-created', (_display, window) => {
            if (this._viewer && window.get_pid() === Number(this._viewer.get_identifier()))
                this._place(window);
        });
        this._switchedId = global.workspace_manager.connect('workspace-switched', (workspaces, from) => {
            if (this.isInView)
                this._from = workspaces.get_workspace_by_index(from);
            this._changed();
        });
        if (wasOpen && this.isRunning)
            this._open();
    }

    get isRunning() { return SIGN.query_exists(null); }
    get isInView() { return !!this._window?.get_workspace()?.active; }

    // As long as Skyfall works there, closing the window only ends the view.
    set isWorking(isWorking) {
        this._isWorking = isWorking;
        this._tell(isWorking ? 'working' : 'done');
    }

    // Pixel for pixel what its window has room for: sharp, and without a rim.
    static get size() {
        const area = Main.layoutManager.getWorkAreaForMonitor(Main.layoutManager.primaryIndex);
        const scale = St.ThemeContext.get_for_stage(global.stage).scale_factor;
        const width = area.width / scale, height = area.height / scale - HEADER;
        const less = Math.min(1, MOST[0] / width, MOST[1] / height);
        return [width, height].map(it => Math.floor(it * less / 2) * 2).join('x');
    }

    // Before it is on the screen, so that it never takes the keys from a
    // person who may be in the middle of a word.
    _place(window) {
        this._window = window;
        const workspaces = global.workspace_manager;
        // Usually only the first monitor has workspaces: what is on another is always in view.
        window.move_to_monitor(global.display.get_primary_monitor());
        let last = workspaces.get_workspace_by_index(workspaces.n_workspaces - 1);
        if (last.active || last.list_windows().some(it => it !== window && !it.is_on_all_workspaces()))
            last = workspaces.append_new_workspace(false, global.get_current_time());
        window.change_workspace(last);
        window.maximize();
        // GNOME would tell the person that it is ready.
        window.hide_from_window_list();
        this._listId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 1000, () => {
            this._listId = 0;
            this._window?.show_in_window_list();
            return GLib.SOURCE_REMOVE;
        });
        window.connect('unmanaging', () => {
            // Nothing is left to see here.
            if (this.isInView && !window.get_workspace().list_windows().some(it => it !== window && !it.is_on_all_workspaces()))
                this.goBack();
            this._window = null;
            this._changed();
        });
        if (this._isWanted)
            GLib.idle_add(GLib.PRIORITY_DEFAULT, () => { this._goThere(); return GLib.SOURCE_REMOVE; });
        this._changed();
    }

    _goThere() {
        this._isWanted = false;
        if (this._window)
            Main.activateWindow(this._window);
    }

    // To where the person was, however they came.
    goBack() {
        const workspaces = global.workspace_manager, all = Array.from({length: workspaces.n_workspaces}, (_, i) => workspaces.get_workspace_by_index(i));
        // GNOME takes an empty one away once nobody is there.
        const here = this._window.get_workspace(), at = here.index();
        const to = [this._from, all[at - 1], all[at + 1]].find(it => it !== here && all.includes(it));
        to?.activate(global.get_current_time());
    }

    // Skyfall begins to work there. Once for each such desktop: who closed the
    // window does not want it back with the next request.
    begin() {
        this.isWorking = true;
        let id = null;
        try {
            id = new TextDecoder().decode(SIGN.load_contents(null)[1]);
        } catch {
            return;
        }
        if (id === shown)
            return;
        shown = id;
        this._open();
    }

    // The person wants to see it now, or has seen it.
    toggle() {
        if (this.isInView) {
            this.goBack();
            return;
        }
        this._isWanted = true;
        if (this._window)
            this._goThere();
        else
            this._open();
    }

    giveBack() { this._tell('give back'); }

    _tell(what) {
        try {
            this._viewer?.get_stdin_pipe().write_all(new TextEncoder().encode(`${what}\n`), null);
        } catch {
            // It has just ended.
        }
    }

    _open() {
        if (this._viewer)
            return;
        const viewer = this._viewer = Gio.Subprocess.new([SKYFALL, 'desktop', 'watch', 'bar'],
            Gio.SubprocessFlags.STDIN_PIPE | Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_SILENCE);
        this._tell(this._isWorking ? 'working' : 'done');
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
            if (line === null) {
                this._viewer = null;
                this._take(false);
                if (this._isWanted && this.isRunning)
                    this._failed('My workspace can’t be shown. To see why, run in a terminal: skyfall desktop watch');
                this._isWanted = false;
                return;
            }
            if (line === 'close')
                this._close();
            else
                this._take(line === 'taken');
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

    // The person closed the window. Once Skyfall is done there, that ends the
    // desktop too, unless something asks whether to save it.
    _close() {
        if (this._isWorking) {
            this._viewer.send_signal(15);
            return;
        }
        const process = Gio.Subprocess.new([SKYFALL, 'desktop', 'close'],
            Gio.SubprocessFlags.STDOUT_SILENCE | Gio.SubprocessFlags.STDERR_SILENCE);
        process.wait_async(null, () => {
            if (!process.get_successful())
                this._tell('unsaved');
        });
    }

    destroy() {
        global.display.disconnect(this._createdId);
        global.workspace_manager.disconnect(this._switchedId);
        if (this._listId)
            GLib.source_remove(this._listId);
        const viewer = this._viewer;
        wasOpen = !!viewer;
        this._changed = () => {};
        this._viewer = null;
        this.isTaken = false;
        viewer?.send_signal(15);
    }
}
