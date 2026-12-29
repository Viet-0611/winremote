using System.Diagnostics;
using System.Runtime.InteropServices;

namespace WindowsAgent;

internal static class NativeInput
{
    private const uint INPUT_MOUSE = 0;
    private const uint INPUT_KEYBOARD = 1;

    private const uint MOUSEEVENTF_MOVE = 0x0001;
    private const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    private const uint MOUSEEVENTF_LEFTUP = 0x0004;
    private const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
    private const uint MOUSEEVENTF_RIGHTUP = 0x0010;
    private const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
    private const uint MOUSEEVENTF_MIDDLEUP = 0x0040;
    private const uint MOUSEEVENTF_WHEEL = 0x0800;
    private const uint MOUSEEVENTF_HWHEEL = 0x01000;
    private const uint MOUSEEVENTF_ABSOLUTE = 0x8000;
    private const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;

    private const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
    private const uint KEYEVENTF_KEYUP = 0x0002;
    private const uint KEYEVENTF_UNICODE = 0x0004;

    private const int SM_XVIRTUALSCREEN = 76;
    private const int SM_YVIRTUALSCREEN = 77;
    private const int SM_CXVIRTUALSCREEN = 78;
    private const int SM_CYVIRTUALSCREEN = 79;

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT
    {
        public uint type;
        public InputUnion u;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public int mouseData;
        public uint dwFlags;
        public uint time;
        public nint dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public nint dwExtraInfo;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool LockWorkStation();

    [DllImport("powrprof.dll", SetLastError = true)]
    private static extern bool SetSuspendState(bool hibernate, bool forceCritical, bool disableWakeEvent);

    private static readonly Dictionary<string, (ushort Vk, bool Extended)> KeyMap = new(StringComparer.OrdinalIgnoreCase)
    {
        ["enter"] = (0x0D, false),
        ["return"] = (0x0D, false),
        ["backspace"] = (0x08, false),
        ["tab"] = (0x09, false),
        ["esc"] = (0x1B, false),
        ["escape"] = (0x1B, false),
        ["space"] = (0x20, false),
        ["delete"] = (0x2E, true),
        ["del"] = (0x2E, true),
        ["insert"] = (0x2D, true),
        ["home"] = (0x24, true),
        ["end"] = (0x23, true),
        ["pageup"] = (0x21, true),
        ["pagedown"] = (0x22, true),
        ["left"] = (0x25, true),
        ["up"] = (0x26, true),
        ["right"] = (0x27, true),
        ["down"] = (0x28, true),
        ["ctrl"] = (0x11, false),
        ["control"] = (0x11, false),
        ["alt"] = (0x12, false),
        ["shift"] = (0x10, false),
        ["win"] = (0x5B, true),
        ["meta"] = (0x5B, true),
        ["super"] = (0x5B, true),
        ["cmd"] = (0x5B, true),
        ["capslock"] = (0x14, false),
        ["volup"] = (0xAF, true),
        ["voldown"] = (0xAE, true),
        ["mute"] = (0xAD, true),
        ["playpause"] = (0xB3, true),
        ["nexttrack"] = (0xB0, true),
        ["prevtrack"] = (0xB1, true),
        ["f1"] = (0x70, false),
        ["f2"] = (0x71, false),
        ["f3"] = (0x72, false),
        ["f4"] = (0x73, false),
        ["f5"] = (0x74, false),
        ["f6"] = (0x75, false),
        ["f7"] = (0x76, false),
        ["f8"] = (0x77, false),
        ["f9"] = (0x78, false),
        ["f10"] = (0x79, false),
        ["f11"] = (0x7A, false),
        ["f12"] = (0x7B, false),
    };

    public static void MoveRelative(int dx, int dy)
    {
        var input = new INPUT
        {
            type = INPUT_MOUSE,
            u = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    dx = dx,
                    dy = dy,
                    dwFlags = MOUSEEVENTF_MOVE
                }
            }
        };
        SendInput(1, [input], Marshal.SizeOf<INPUT>());
    }

    public static void MoveAbsoluteNormalized(double nx, double ny)
    {
        var bounds = Screen.PrimaryScreen?.Bounds ?? new Rectangle(0, 0, 1920, 1080);
        int targetX = bounds.Left + (int)Math.Round(Math.Clamp(nx, 0, 1) * Math.Max(1, bounds.Width - 1));
        int targetY = bounds.Top + (int)Math.Round(Math.Clamp(ny, 0, 1) * Math.Max(1, bounds.Height - 1));

        int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
        int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
        int vw = Math.Max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
        int vh = Math.Max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));

        int absX = (int)Math.Round((targetX - vx) * 65535.0 / (vw - 1));
        int absY = (int)Math.Round((targetY - vy) * 65535.0 / (vh - 1));

        var input = new INPUT
        {
            type = INPUT_MOUSE,
            u = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    dx = absX,
                    dy = absY,
                    dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK
                }
            }
        };
        SendInput(1, [input], Marshal.SizeOf<INPUT>());
    }

    public static void MouseButton(string button, string action)
    {
        (uint down, uint up) = button.ToLowerInvariant() switch
        {
            "right" => (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP),
            "middle" => (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP),
            _ => (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP)
        };

        switch (action.ToLowerInvariant())
        {
            case "down":
                SendMouseFlag(down);
                break;
            case "up":
                SendMouseFlag(up);
                break;
            case "double":
                SendMouseFlag(down);
                SendMouseFlag(up);
                SendMouseFlag(down);
                SendMouseFlag(up);
                break;
            default:
                SendMouseFlag(down);
                SendMouseFlag(up);
                break;
        }
    }

    public static void Scroll(int dx, int dy)
    {
        var inputs = new List<INPUT>(2);
        if (dy != 0)
        {
            inputs.Add(new INPUT
            {
                type = INPUT_MOUSE,
                u = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        mouseData = dy,
                        dwFlags = MOUSEEVENTF_WHEEL
                    }
                }
            });
        }
        if (dx != 0)
        {
            inputs.Add(new INPUT
            {
                type = INPUT_MOUSE,
                u = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        mouseData = dx,
                        dwFlags = MOUSEEVENTF_HWHEEL
                    }
                }
            });
        }
        if (inputs.Count > 0)
        {
            SendInput((uint)inputs.Count, inputs.ToArray(), Marshal.SizeOf<INPUT>());
        }
    }

    public static void TypeText(string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return;
        }

        var inputs = new List<INPUT>(text.Length * 2);
        foreach (char ch in text)
        {
            if (ch == '\r') continue;
            if (ch == '\n')
            {
                inputs.Add(CreateKeyInput(0x0D, false, false));
                inputs.Add(CreateKeyInput(0x0D, false, true));
                continue;
            }

            inputs.Add(new INPUT
            {
                type = INPUT_KEYBOARD,
                u = new InputUnion
                {
                    ki = new KEYBDINPUT
                    {
                        wVk = 0,
                        wScan = ch,
                        dwFlags = KEYEVENTF_UNICODE
                    }
                }
            });
            inputs.Add(new INPUT
            {
                type = INPUT_KEYBOARD,
                u = new InputUnion
                {
                    ki = new KEYBDINPUT
                    {
                        wVk = 0,
                        wScan = ch,
                        dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP
                    }
                }
            });
        }

        if (inputs.Count > 0)
        {
            SendInput((uint)inputs.Count, inputs.ToArray(), Marshal.SizeOf<INPUT>());
        }
    }

    public static bool SendKey(string key, string[]? modifiers = null)
    {
        if (!TryResolveKey(key, out ushort vk, out bool extended))
        {
            return false;
        }

        var modVks = new List<(ushort Vk, bool Extended)>();
        if (modifiers is not null)
        {
            foreach (string mod in modifiers)
            {
                if (TryResolveKey(mod, out ushort mvk, out bool mext))
                {
                    modVks.Add((mvk, mext));
                }
            }
        }

        var inputs = new List<INPUT>(modVks.Count * 2 + 2);
        foreach (var (mvk, mext) in modVks)
        {
            inputs.Add(CreateKeyInput(mvk, mext, false));
        }

        inputs.Add(CreateKeyInput(vk, extended, false));
        inputs.Add(CreateKeyInput(vk, extended, true));

        for (int i = modVks.Count - 1; i >= 0; i--)
        {
            inputs.Add(CreateKeyInput(modVks[i].Vk, modVks[i].Extended, true));
        }

        SendInput((uint)inputs.Count, inputs.ToArray(), Marshal.SizeOf<INPUT>());
        return true;
    }

    public static void SystemAction(string action)
    {
        switch (action.ToLowerInvariant())
        {
            case "lock":
                LockWorkStation();
                break;
            case "sleep":
                SetSuspendState(false, false, false);
                break;
            case "restart":
                Process.Start(new ProcessStartInfo("shutdown", "/r /t 0") { CreateNoWindow = true, UseShellExecute = false });
                break;
            case "shutdown":
                Process.Start(new ProcessStartInfo("shutdown", "/s /t 0") { CreateNoWindow = true, UseShellExecute = false });
                break;
        }
    }

    private static bool TryResolveKey(string key, out ushort vk, out bool extended)
    {
        if (KeyMap.TryGetValue(key, out var mapped))
        {
            vk = mapped.Vk;
            extended = mapped.Extended;
            return true;
        }

        if (key.Length == 1)
        {
            char c = char.ToUpperInvariant(key[0]);
            if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))
            {
                vk = c;
                extended = false;
                return true;
            }
        }

        vk = 0;
        extended = false;
        return false;
    }

    private static void SendMouseFlag(uint flag)
    {
        var input = new INPUT
        {
            type = INPUT_MOUSE,
            u = new InputUnion
            {
                mi = new MOUSEINPUT { dwFlags = flag }
            }
        };
        SendInput(1, [input], Marshal.SizeOf<INPUT>());
    }

    private static INPUT CreateKeyInput(ushort vk, bool extended, bool keyUp)
    {
        uint flags = 0;
        if (extended) flags |= KEYEVENTF_EXTENDEDKEY;
        if (keyUp) flags |= KEYEVENTF_KEYUP;

        return new INPUT
        {
            type = INPUT_KEYBOARD,
            u = new InputUnion
            {
                ki = new KEYBDINPUT
                {
                    wVk = vk,
                    dwFlags = flags
                }
            }
        };
    }
}
