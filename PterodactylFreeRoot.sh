const https = require("https");
const fs = require("fs");
const path = require("path");
const { spawn, spawnSync } = require("child_process");
const readline = require("readline");

const BASE = __dirname;
const PROOT = path.join(BASE, "proot");
const LAST_DISTRO_FILE = path.join(BASE, ".last-distro");

const UBUNTU_SERVER = "https://cdimage.ubuntu.com/ubuntu-base/releases";
const DEBIAN_SERVER = "https://raw.githubusercontent.com/debuerreotype/docker-debian-artifacts";

const ARCH_MAP = {
    x64: "amd64", amd64: "amd64",
    arm64: "arm64", aarch64: "arm64",
    arm: "armhf", armhf: "armhf", armv7l: "armhf",
    ia32: "i386", i386: "i386", x86: "i386"
};

const DEBIAN_ARCH = {
    amd64: "amd64",
    arm64: "arm64v8",
    armhf: "arm32v7",
    i386: "i386"
};

function detectArchitecture() {
    for (const value of [process.arch, process.env.HOSTTYPE, process.env.ARCH]) {
        if (value && ARCH_MAP[String(value).toLowerCase().trim()]) {
            return ARCH_MAP[String(value).toLowerCase().trim()];
        }
    }

    const result = spawnSync("uname", ["-m"], { encoding: "utf8" });
    if (result.status === 0) {
        return ARCH_MAP[result.stdout.trim().toLowerCase()] || null;
    }
    return null;
}

const ARCH = detectArchitecture();
if (!ARCH) {
    console.log("Arsitektur tidak didukung!");
    process.exit(1);
}

const DISTROS = {
    debian: [
        { name: "Debian 13 Trixie", distro: "debian", version: "trixie", id: "debian13" },
        { name: "Debian 12 Bookworm", distro: "debian", version: "bookworm", id: "debian12" },
        { name: "Debian 11 Bullseye", distro: "debian", version: "bullseye", id: "debian11" }
    ],
    ubuntu: [
        { name: "Ubuntu 26.04.1 Resolute", distro: "ubuntu", version: "resolute", release: "26.04.1", id: "ubuntu26" },
        { name: "Ubuntu 24.04.5 Noble Numbat", distro: "ubuntu", version: "noble", release: "24.04.5", id: "ubuntu24" },
        { name: "Ubuntu 22.04.5 Jammy Jellyfish", distro: "ubuntu", version: "jammy", release: "22.04.5", id: "ubuntu22" },
        { name: "Ubuntu 20.04.5 Focal Fossa", distro: "ubuntu", version: "focal", release: "20.04.5", id: "ubuntu20" }
    ]
};

const ALL_DISTROS = [...DISTROS.debian, ...DISTROS.ubuntu];
const ROOTFS_CACHE = new Map();

function ask(question) {
    return new Promise(resolve => {
        const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
        rl.question(question + "\n", answer => {
            rl.close();
            resolve(answer.trim());
        });
    });
}

function clearTerminal() { process.stdout.write("\x1Bc"); }
function fakeEnter() { process.stdout.write("\r\n"); }

function request(url, redirects = 10, method = "GET") {
    return new Promise((resolve, reject) => {
        let parsed;
        try { parsed = new URL(url); }
        catch (error) { return reject(error); }

        if (parsed.protocol !== "https:") {
            return reject(new Error("URL harus menggunakan HTTPS."));
        }

        const req = https.request(parsed, {
            method,
            headers: { "User-Agent": "Linux-Rootfs-Installer/5.0" },
            timeout: 60000
        }, res => {
            if ([301, 302, 303, 307, 308].includes(res.statusCode)) {
                const location = res.headers.location;
                res.resume();
                if (!redirects || !location) return reject(new Error("Redirect gagal."));
                return resolve(request(new URL(location, url).href, redirects - 1, method));
            }

            if (res.statusCode < 200 || res.statusCode >= 300) {
                res.resume();
                return reject(new Error("HTTP " + res.statusCode + ": " + url));
            }
            resolve(res);
        });

        req.on("timeout", () => req.destroy(new Error("Koneksi timeout.")));
        req.on("error", reject);
        req.end();
    });
}

async function checkURL(url) {
    try {
        const response = await request(url, 10, "HEAD");
        response.resume();
        return true;
    } catch (headError) {
        try {
            const response = await request(url, 10, "GET");
            response.destroy();
            return true;
        } catch (getError) {
            throw new Error("URL rootfs tidak tersedia: " + getError.message);
        }
    }
}

async function download(url, destination) {
    console.log("\n================================");
    console.log("MEMULAI DOWNLOAD");
    console.log("================================");
    console.log(url);

    fs.rmSync(destination, { force: true });

    try {
        const response = await request(url);
        await new Promise((resolve, reject) => {
            const file = fs.createWriteStream(destination);
            let settled = false;

            const fail = error => {
                if (settled) return;
                settled = true;
                file.destroy();
                fs.rmSync(destination, { force: true });
                reject(error);
            };

            response.on("error", fail);
            response.on("aborted", () => fail(new Error("Download terputus.")));
            file.on("error", fail);
            file.on("finish", () => {
                if (settled) return;
                settled = true;
                file.close(resolve);
            });
            response.pipe(file);
        });

        if (!fs.existsSync(destination) || fs.statSync(destination).size === 0) {
            throw new Error("File download kosong.");
        }

        console.log("\nDownload berhasil!");
        console.log("Ukuran:", (fs.statSync(destination).size / 1048576).toFixed(2), "MB");
    } catch (error) {
        fs.rmSync(destination, { force: true });
        throw new Error("Download gagal: " + error.message);
    }
}

function run(command, args, options = {}) {
    return new Promise((resolve, reject) => {
        const child = spawn(command, args, { stdio: "inherit", ...options });
        child.on("error", reject);
        child.on("close", code => {
            if (code === 0) resolve();
            else reject(new Error(`${command} berhenti dengan kode ${code}`));
        });
    });
}

async function findRootfsURL(config) {
    if (ROOTFS_CACHE.has(config.id)) return ROOTFS_CACHE.get(config.id);

    let url;
    console.log("\nMencari rootfs...");
    console.log("Distro:", config.name);
    console.log("Arsitektur:", ARCH);

    if (config.distro === "ubuntu") {
        if (!["amd64", "arm64", "armhf"].includes(ARCH)) {
            throw new Error("Ubuntu Base tidak menyediakan arsitektur " + ARCH);
        }
        if (!config.release) throw new Error("Versi release Ubuntu belum ditentukan.");

        const filename = `ubuntu-base-${config.release}-base-${ARCH}.tar.gz`;
        url = `${UBUNTU_SERVER}/${config.release}/release/${filename}`;
    } else if (config.distro === "debian") {
        const debianArch = DEBIAN_ARCH[ARCH];
        if (!debianArch) throw new Error("Debian tidak mendukung arsitektur " + ARCH);

        url = `${DEBIAN_SERVER}/dist-${debianArch}/${config.version}/oci/blobs/rootfs.tar.gz`;
    } else {
        throw new Error("Distro tidak dikenal.");
    }

    console.log("\nMemeriksa URL rootfs...");
    console.log(url);
    await checkURL(url);

    ROOTFS_CACHE.set(config.id, url);
    console.log("\nURL ROOTFS VALID!");
    return url;
}

async function getRootfsURL(config) {
    console.log("\nMenyiapkan:", config.name);
    console.log("Arsitektur:", ARCH);
    return findRootfsURL(config);
}

const PROOT_URLS = {
    amd64: "https://github.com/upleung/proot-releases/releases/latest/download/proot-v5.5.0-x86_64-static",
    arm64: "https://github.com/upleung/proot-releases/releases/latest/download/proot-v5.5.0-aarch64-static",
    armhf: "https://github.com/upleung/proot-releases/releases/latest/download/proot-v5.5.0-arm-static"
};

function validateProot(binary) {
    if (!fs.existsSync(binary)) return false;
    const result = spawnSync(binary, ["--version"], {
        encoding: "utf8", timeout: 15000, stdio: ["ignore", "pipe", "pipe"]
    });
    return !result.error && result.status === 0;
}

async function installProot() {
    console.log("\n================================");
    console.log("PROOT INSTALLER");
    console.log("================================");
    console.log("Arsitektur:", ARCH);

    if (fs.existsSync(PROOT)) {
        console.log("\nMemeriksa PRoot lokal...");
        if (validateProot(PROOT)) {
            console.log("PRoot lokal cocok!");
            return PROOT;
        }
        fs.rmSync(PROOT, { force: true });
    }

    const systemProot = spawnSync("sh", ["-c", "command -v proot"], { encoding: "utf8" });
    if (systemProot.status === 0) {
        const systemPath = systemProot.stdout.trim();
        if (systemPath && validateProot(systemPath)) {
            console.log("Menggunakan PRoot sistem.");
            return systemPath;
        }
    }

    const url = PROOT_URLS[ARCH];
    if (!url) throw new Error("Binary PRoot tidak tersedia untuk " + ARCH);

    console.log("\nMengunduh PRoot:", ARCH);
    await download(url, PROOT);
    fs.chmodSync(PROOT, 0o755);

    if (!validateProot(PROOT)) {
        fs.rmSync(PROOT, { force: true });
        throw new Error("PRoot gagal dijalankan.");
    }

    console.log("\nPRoot berhasil dipasang!");
    return PROOT;
}

function configureDNS(rootfs) {
    const etc = path.join(rootfs, "etc");
    fs.mkdirSync(etc, { recursive: true });
    const resolv = path.join(etc, "resolv.conf");
    fs.rmSync(resolv, { force: true });
    fs.writeFileSync(resolv, "nameserver 1.1.1.1\nnameserver 8.8.8.8\n");
}

function configureHostname(rootfs, config) {
    const etc = path.join(rootfs, "etc");
    fs.mkdirSync(etc, { recursive: true });
    fs.writeFileSync(path.join(etc, "hostname"), config.id + "\n");
    fs.writeFileSync(path.join(etc, "hosts"),
        `127.0.0.1 localhost
127.0.1.1 ${config.id}

::1 localhost ip6-localhost ip6-loopback
`);
}

function configureGroups(rootfs) {
    const groupFile = path.join(rootfs, "etc", "group");
    fs.mkdirSync(path.dirname(groupFile), { recursive: true });
    if (!fs.existsSync(groupFile)) fs.writeFileSync(groupFile, "");

    let content = fs.readFileSync(groupFile, "utf8");
    const existing = new Set(content.split("\n").map(line => line.trim().split(":")[2]).filter(Boolean));
    const gids = new Set();

    const addGid = value => {
        const gid = Number(value);
        if (Number.isInteger(gid) && gid >= 0) gids.add(gid);
    };

    try {
        if (typeof process.getgroups === "function") process.getgroups().forEach(addGid);
        if (typeof process.getgid === "function") addGid(process.getgid());
        if (typeof process.getegid === "function") addGid(process.getegid());
    } catch {}

    try {
        const status = fs.readFileSync("/proc/self/status", "utf8");
        const gidLine = status.match(/^Gid:\s+(.+)$/m);
        const groupsLine = status.match(/^Groups:\s*(.*)$/m);
        if (gidLine) gidLine[1].trim().split(/\s+/).forEach(addGid);
        if (groupsLine && groupsLine[1].trim()) groupsLine[1].trim().split(/\s+/).forEach(addGid);
    } catch {}

    for (const gid of gids) {
        const id = String(gid);
        if (!existing.has(id)) {
            content += `hostgroup${id}:x:${id}:\n`;
            existing.add(id);
        }
    }
    fs.writeFileSync(groupFile, content);
}

function configureBash(rootfs, config) {
    const root = path.join(rootfs, "root");
    fs.mkdirSync(root, { recursive: true });

    const bashrc = path.join(root, ".bashrc");
    const terminalRC = path.join(root, ".rootfs-terminal.bashrc");
    const markerStart = "# ROOTFS_INSTALLER_PROMPT_START";
    const markerEnd = "# ROOTFS_INSTALLER_PROMPT_END";

    const promptConfig = `
${markerStart}
case "$-" in
*i*) ;;
*) return ;;
esac
unset PROMPT_COMMAND
PS1='root@${config.id}:\\w#\\nroot@${config.id}:\\w# '
PS2='> '
${markerEnd}
`;

    let content = fs.existsSync(bashrc) ? fs.readFileSync(bashrc, "utf8") : "";
    const escapedStart = markerStart.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const escapedEnd = markerEnd.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const managed = new RegExp(`${escapedStart}[\\s\\S]*?${escapedEnd}`, "g");

    content = content.replace(managed, "").trimEnd();
    content += "\n\n" + promptConfig.trim() + "\n";
    fs.writeFileSync(bashrc, content);
    fs.chmodSync(bashrc, 0o644);

    const terminalContent = `
export HOME=/root
export USER=root
export LOGNAME=root
export TERM=xterm-256color
export CLICOLOR=1
export FORCE_COLOR=1
shopt -s checkwinsize cmdhist histappend
[ -f /root/.bashrc ] && source /root/.bashrc
unset PROMPT_COMMAND
PS1='root@${config.id}:\\w#\\nroot@${config.id}:\\w# '
PS2='> '
`;
    fs.writeFileSync(terminalRC, terminalContent);
    fs.chmodSync(terminalRC, 0o644);
}

function configureAPT(rootfs, config) {
    const aptConfig = path.join(rootfs, "etc", "apt", "apt.conf.d");
    fs.mkdirSync(aptConfig, { recursive: true });

    let settings = `
Dpkg::Use-Pty "false";
APT::Color "1";
Dpkg::Progress-Fancy "0";
APT::Get::Assume-Yes "false";
`;

    if (config.distro === "debian" && config.version === "bullseye") {
        settings += `
Acquire::Check-Valid-Until "false";
`;
    }

    fs.writeFileSync(path.join(aptConfig, "99-rootfs-terminal"), settings);
}

function disableExistingSourceFiles(apt) {
    const dir = path.join(apt, "sources.list.d");
    if (!fs.existsSync(dir)) return;

    for (const file of fs.readdirSync(dir)) {
        if (!file.endsWith(".sources") && !file.endsWith(".list")) continue;

        const original = path.join(dir, file);
        const disabled = original + ".disabled";

        if (fs.existsSync(disabled)) continue;

        fs.renameSync(original, disabled);
        console.log("Repository bawaan dinonaktifkan:", file);
    }
}

function configureRepositories(config, rootfs) {
    const apt = path.join(rootfs, "etc", "apt");
    fs.mkdirSync(apt, { recursive: true });

    disableExistingSourceFiles(apt);

    let sources = "";

    if (config.distro === "debian") {
        const components = "main contrib non-free";

        if (config.version === "bullseye") {
            sources = [
                `deb http://archive.debian.org/debian bullseye ${components}`,
                `deb http://archive.debian.org/debian-security bullseye-security ${components}`
            ].join("\n");
        } else {
            const components13 = config.version === "trixie"
                ? "main contrib non-free non-free-firmware"
                : components;

            sources = [
                `deb http://deb.debian.org/debian ${config.version} ${components13}`,
                `deb http://deb.debian.org/debian ${config.version}-updates ${components13}`,
                `deb http://security.debian.org/debian-security ${config.version}-security ${components13}`
            ].join("\n");
        }
    }

    if (config.distro === "ubuntu") {
        const mirror = ARCH === "arm64" || ARCH === "armhf"
            ? "http://ports.ubuntu.com/ubuntu-ports"
            : "http://archive.ubuntu.com/ubuntu";

        if (config.version === "focal") {
            sources = [
                "deb http://old-releases.ubuntu.com/ubuntu/ focal main restricted universe multiverse",
                "deb http://old-releases.ubuntu.com/ubuntu/ focal-updates main restricted universe multiverse",
                "deb http://old-releases.ubuntu.com/ubuntu/ focal-security main restricted universe multiverse"
            ].join("\n");
        } else {
            sources = [
                `deb ${mirror} ${config.version} main restricted universe multiverse`,
                `deb ${mirror} ${config.version}-updates main restricted universe multiverse`,
                `deb ${mirror} ${config.version}-backports main restricted universe multiverse`,
                `deb ${mirror} ${config.version}-security main restricted universe multiverse`
            ].join("\n");
        }
    }

    if (!sources) throw new Error("Konfigurasi repository tidak ditemukan.");

    fs.writeFileSync(path.join(apt, "sources.list"), sources + "\n");
    console.log("Repository berhasil dikonfigurasi:", config.name);
}

function isInstalled(config) {
    const rootfs = path.join(BASE, config.id);
    return fs.existsSync(path.join(rootfs, "bin")) && fs.existsSync(path.join(rootfs, "etc"));
}

function getInstalledDistros() { return ALL_DISTROS.filter(isInstalled); }
function getExistingContainer() {
    const installed = getInstalledDistros();
    return installed.length ? installed[0] : null;
}

function getLastDistro() {
    const installed = getInstalledDistros();
    if (!installed.length) return null;

    try {
        const id = fs.readFileSync(LAST_DISTRO_FILE, "utf8").trim();
        const found = installed.find(item => item.id === id);
        if (found) return found;
    } catch {}
    return installed[0];
}

function saveLastDistro(config) {
    fs.writeFileSync(LAST_DISTRO_FILE, config.id);
}

async function installRootfs(config) {
    const rootfs = path.join(BASE, config.id);
    const archive = path.join(BASE, config.id + ".tar.gz");

    if (isInstalled(config)) {
        console.log(config.name + " sudah terinstall. Membuka instalasi yang ada.");
        return rootfs;
    }

    const existing = getExistingContainer();
    if (existing) {
        throw new Error(`Container ${existing.name} sudah terpasang. Gunakan Reset All untuk mengganti distro.`);
    }

    if (fs.existsSync(rootfs)) fs.rmSync(rootfs, { recursive: true, force: true });
    fs.mkdirSync(rootfs, { recursive: true });

    try {
        const url = await getRootfsURL(config);
        await download(url, archive);

        console.log("\nMengekstrak", config.name, "...");
        await run("tar", ["-xzf", archive, "-C", rootfs]);
        fs.rmSync(archive, { force: true });

        if (!isInstalled(config)) throw new Error("Rootfs tidak lengkap setelah ekstraksi.");
        console.log("\nRootfs berhasil dipasang!");
        return rootfs;
    } catch (error) {
        fs.rmSync(archive, { force: true });
        fs.rmSync(rootfs, { recursive: true, force: true });
        ROOTFS_CACHE.delete(config.id);
        throw error;
    }
}

async function startLinux(config) {
    const rootfs = await installRootfs(config);

    configureDNS(rootfs);
    configureHostname(rootfs, config);
    configureGroups(rootfs);
    configureBash(rootfs, config);
    configureRepositories(config, rootfs);
    configureAPT(rootfs, config);

    const prootPath = await installProot();
    saveLastDistro(config);
    clearTerminal();

    console.log("================================");
    console.log("MEMULAI " + config.name);
    console.log("================================");
    console.log("Host architecture:", ARCH);
    console.log("PRoot:", prootPath);

    const child = spawn(prootPath, [
        "-0", "-r", rootfs, "-w", "/root",
        "-b", "/dev", "-b", "/proc", "-b", "/sys", "-b", "/tmp",
        "/usr/bin/env", "-i",
        "HOME=/root", "USER=root", "LOGNAME=root",
        "TERM=xterm-256color", "CLICOLOR=1", "FORCE_COLOR=1",
        "DEBIAN_FRONTEND=readline",
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "/bin/bash", "--noprofile", "--rcfile",
        "/root/.rootfs-terminal.bashrc", "-i"
    ], { stdio: "inherit", env: process.env });

    await new Promise((resolve, reject) => {
        child.once("error", error => reject(new Error("Gagal menjalankan PRoot: " + error.message)));
        child.once("exit", (code, signal) => {
            clearTerminal();
            console.log("Linux berhenti.");
            console.log("Exit code:", code);
            if (signal) console.log("Signal:", signal);
            resolve();
        });
    });
}

async function loginDirect() {
    const config = getLastDistro();
    clearTerminal();

    if (!config) {
        console.log("Belum ada container yang terinstall.");
        await ask("Tekan Enter untuk kembali...");
        return;
    }

    try {
        await startLinux(config);
    } catch (error) {
        clearTerminal();
        console.error("GAGAL MASUK:", error.message);
        await ask("Tekan Enter untuk kembali...");
    }
}

async function resetAll() {
    clearTerminal();
    console.log("========== RESET ALL ==========");
    console.log("Semua isi folder akan dihapus kecuali index.js, node, dan server.jar!");

    const answer = await ask("Lanjut reset? (y/n)");
    fakeEnter();

    if (answer.toLowerCase() !== "y") {
        console.log("Reset dibatalkan.");
        await ask("Tekan Enter untuk kembali...");
        return;
    }

    const protectedItems = new Set([path.basename(__filename), "node", "server.jar"]);

    for (const item of fs.readdirSync(BASE)) {
        if (protectedItems.has(item)) {
            console.log("Dipertahankan:", item);
            continue;
        }
        const target = path.resolve(BASE, item);

        try {
            fs.rmSync(target, { recursive: true, force: true });
            console.log("Dihapus:", item);
        } catch (error) {
            console.log("Gagal:", item, error.message);
        }
    }

    ROOTFS_CACHE.clear();
    console.log("\nReset selesai! File yang dilindungi aman.");
    await ask("Tekan Enter untuk kembali...");
}

async function versionMenu(type) {
    clearTerminal();
    const versions = DISTROS[type];

    while (true) {
        clearTerminal();
        const existing = getExistingContainer();

        console.log("========== " + type.toUpperCase() + " ==========");
        console.log("Arsitektur:", ARCH);
        console.log("");

        versions.forEach((distro, index) => {
            let status = "";
            if (isInstalled(distro)) status = " [SUDAH TERINSTALL]";
            else if (existing) status = " [DIKUNCI]";
            console.log(`${index + 1}. ${distro.name}${status}`);
        });

        console.log("\n0. Kembali");
        const choice = await ask("Pilih versi:");
        fakeEnter();

        if (choice === "0") return;
        const config = versions[Number(choice) - 1];

        if (!config) {
            console.log("Pilihan tidak valid.");
            await ask("Tekan Enter untuk lanjut...");
            continue;
        }

        if (isInstalled(config)) {
            console.log("\n" + config.name + " sudah terinstall!");
            console.log("Membuka terminal yang sudah terpasang...");
            try {
                await startLinux(config);
            } catch (error) {
                console.error("ERROR:", error.message);
                await ask("Tekan Enter untuk kembali...");
            }
            continue;
        }

        const current = getExistingContainer();
        if (current) {
            console.log("\nINSTALLASI DITOLAK!");
            console.log("Container yang sudah terpasang:", current.name);
            console.log("Kamu hanya boleh menggunakan satu container.");
            console.log("Gunakan Reset All jika ingin mengganti distro.");
            await ask("Tekan Enter untuk kembali...");
            continue;
        }

        try {
            await startLinux(config);
        } catch (error) {
            clearTerminal();
            console.error("\nINSTALLASI GAGAL:", error.message);
            await ask("Tekan Enter untuk kembali...");
        }
    }
}

async function main() {
    while (true) {
        clearTerminal();
        const current = getLastDistro();

        console.log("================================");
        console.log("       LINUX ROOTFS INSTALLER");
        console.log("================================");
        console.log("Arsitektur terdeteksi:", ARCH);
        console.log("");
        console.log("1. Debian");
        console.log("2. Ubuntu");
        console.log(current
            ? `3. Masuk Terminal (${current.name})`
            : "3. Masuk Terminal [BELUM ADA CONTAINER]");
        console.log("4. Reset All");
        console.log("0. Keluar");
        console.log("================================");

        const choice = await ask("Pilih:");
        fakeEnter();

        if (choice === "0") {
            clearTerminal();
            console.log("Keluar.");
            return;
        }
        if (choice === "1") await versionMenu("debian");
        else if (choice === "2") await versionMenu("ubuntu");
        else if (choice === "3") await loginDirect();
        else if (choice === "4") await resetAll();
        else {
            console.log("Pilihan tidak valid.");
            await ask("Tekan Enter untuk lanjut...");
        }
    }
}

main().catch(error => {
    clearTerminal();
    console.error("\nERROR:", error.message);
});
