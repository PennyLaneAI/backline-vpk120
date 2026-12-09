/* SPDX-License-Identifier: Apache-2.0 */
/* Copyright 2026 Xanadu Quantum Technologies Inc. */
/*
 * hsb-echo - CPU coprocessor test peer for backline-hsb.
 *
 * HSB writes each request into a ring here as a UC RDMA WRITE (the bitstream needs
 * patches/0001), or sends it as a UC SEND with -S (patches/0009). hsb-echo answers with a UC SEND
 * of the request's first 16 bytes to QP 2 (HSB sensor-TX 0).
 *
 *   hsb-echo -d mlx5_1 [-i ib_port] [-g gid_index] [-p tcp_port] [-s slots] [-z slot_size] [-c cpu]
 *            [-r] [-I | -S] [-f bl16|cuqr]
 *
 *   -z  slot size in bytes, a multiple of 128 (default 128), as cudaq-realtime's --slot-size
 *   -r  realtime: SCHED_FIFO and /dev/cpu_dma_latency = 0 (needs root)
 *   -I  ask for WRITE_WITH_IMM instead (stock HSB, imm = {psn[19:0], slot[11:0]}), which takes a
 *       receive per request
 *   -S  ask for SEND instead (patches/0009): one receive per slot, posted in slot order, so
 *       request n lands in slot n mod slots
 *   -f cuqr  answer cudaq-realtime frames:
 *       implies -I unless -S, takes each request on its receive completion, and replies
 *       with CUQS; rpc_increment adds 1 to each argument byte, anything else gets status -1
 *
 * With `hsbctl stream` on the board (it asks for 0-byte replies), hsb-echo is a sink instead: it
 * needs -I, takes one frame per slot of -z bytes, checks HSB's data_gen counter, and prints the
 * rate and any losses.
 *
 * Serves one session (common/include/hsb_handshake.h), then exits. The RoCE interface must
 * be in HSB's subnet (HSB host port 0: 192.168.0.2).
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/socket.h>

#include "cuqr.h"
#include "hsb_handshake.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <infiniband/verbs.h>
#include <inttypes.h>
#include <netinet/in.h>
#include <sched.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define HSB_PAGE 128u /* HSB's page: slot pitches are multiples of it */
#define CHECK_STRIDE 1024u /* sink: a counter word checked every 1 KB (each 8+ page packet) */
#define MAX_RECV 512u
#define MAX_SEND 64u
#define SIGNAL_EVERY 32u

static int die(const char *what)
{
    fprintf(stderr, "hsb-echo: %s: %s\n", what, strerror(errno));
    exit(1);
}

static int read_full(int fd, void *buf, size_t n)
{
    uint8_t *p = buf;
    while (n) {
        ssize_t r = read(fd, p, n);
        if (r <= 0) {
            return -1;
        }
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static int write_full(int fd, const void *buf, size_t n)
{
    const uint8_t *p = buf;
    while (n) {
        ssize_t r = write(fd, p, n);
        if (r <= 0) {
            return -1;
        }
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static int read_sysfs(const char *path, char *buf, size_t n)
{
    FILE *f = fopen(path, "r");
    if (!f) {
        return -1;
    }
    if (!fgets(buf, (int)n, f)) {
        fclose(f);
        return -1;
    }
    fclose(f);
    buf[strcspn(buf, "\n")] = 0;
    return 0;
}

/* spin-wait hint */
static inline void cpu_relax(void)
{
#if defined(__x86_64__) || defined(__i386__)
    __builtin_ia32_pause();
#elif defined(__aarch64__)
    __asm__ __volatile__("yield" ::: "memory");
#endif
}

/* The seq dword of a ring slot, as the NIC last wrote it */
static uint32_t seq_at(const uint8_t *ring, unsigned pitch, uint32_t slot, uint32_t seq_off)
{
    return *(const volatile uint32_t *)(ring + (size_t)slot * pitch + seq_off);
}

/* Answer the CUQR request `req`. Returns the status. */
static int reply_cuqr(struct ibv_qp *qp, const uint8_t *req, uint32_t frame_bytes,
                      uint32_t reply_bytes, uint64_t wr_id, int sig)
{
    uint8_t out[64] = {0};
    struct cuqr_header q;
    memcpy(&q, req, sizeof(q));

    // Check if the request is a valid CUQR request
    struct cuqr_response r = {.magic = CUQS_MAGIC,
                              .request_id = q.request_id,
                              .ptp_timestamp = q.ptp_timestamp};
    if (q.magic == CUQR_MAGIC && q.function_id == CUQR_RPC_INCREMENT &&
        sizeof(q) + q.arg_len <= frame_bytes &&
        sizeof(r) + q.arg_len <= reply_bytes) {
      r.result_len = q.arg_len;
      for (uint32_t k = 0; k < q.arg_len; k++) {
        out[sizeof(r) + k] = (uint8_t)(req[sizeof(q) + k] + 1);
      }
    } else {
      r.status = -1;
    }

    // Copy the response to the output buffer
    memcpy(out, &r, sizeof(r));

    // Post the send
    struct ibv_sge sge = {.addr = (uintptr_t)out, .length = reply_bytes};
    struct ibv_send_wr wr = {.wr_id = wr_id,
                             .sg_list = &sge,
                             .num_sge = 1,
                             .opcode = IBV_WR_SEND,
                             .send_flags = IBV_SEND_INLINE | (sig ? IBV_SEND_SIGNALED : 0)};
    struct ibv_send_wr *bad;
    if (ibv_post_send(qp, &wr, &bad)) {
        die("ibv_post_send");
    }
    return r.status;
}

/* Retire one signaled send completion, i.e. SIGNAL_EVERY sends. Returns 0 if none is ready. */
static int reap_send(struct ibv_cq *scq, unsigned *inflight, uint64_t *errors)
{
    struct ibv_wc swc;
    int k = ibv_poll_cq(scq, 1, &swc);
    if (k < 0) {
        die("ibv_poll_cq (send)");
    }
    if (k == 0) {
        return 0;
    }
    if (swc.status != IBV_WC_SUCCESS) {
        fprintf(stderr, "hsb-echo: send completion %s\n", ibv_wc_status_str(swc.status));
        (*errors)++;
    }
    *inflight -= SIGNAL_EVERY;
    return 1;
}

/* A receive for a SEND into ring slot `slot`; the ring's MR starts at IOVA 0 */
static void post_slot_recv(struct ibv_qp *qp, unsigned pitch, uint32_t lkey, uint32_t slot)
{
    struct ibv_sge sge = {.addr = (uint64_t)slot * pitch, .length = pitch, .lkey = lkey};
    struct ibv_recv_wr wr = {.wr_id = slot, .sg_list = &sge, .num_sge = 1}, *bad;
    if (ibv_post_recv(qp, &wr, &bad)) {
        die("ibv_post_recv");
    }
}

static void post_recvs(struct ibv_qp *qp, unsigned n)
{
    /* WRITE_WITH_IMM consumes a receive but scatters nothing: zero-SGE receives */
    for (unsigned i = 0; i < n; i++) {
        struct ibv_recv_wr wr = {.wr_id = i, .sg_list = NULL, .num_sge = 0}, *bad;
        if (ibv_post_recv(qp, &wr, &bad)) {
            die("ibv_post_recv");
        }
    }
}

static double now_s(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

/*
 * Sink: take the frames HSB streams until the controller hangs up. Each frame fills one ring
 * slot of `frame_bytes` and ends in a WRITE_WITH_IMM whose imm names the slot. The data is
 * data_gen's 16-bit counter. One word per CHECK_STRIDE is checked and then overwritten, so a
 * packet that never arrives shows up the next time round the ring. Returns the problems seen.
 */
static uint64_t stream_sink(int fd, struct ibv_qp *qp, struct ibv_cq *rcq, uint8_t *ring,
                         unsigned slots, unsigned pitch, uint32_t frame_bytes)
{
    uint64_t frames = 0, lost = 0, bad = 0, errors = 0, shown = 0, last = 0;
    uint32_t psn = 0; /* the last frame's PSN, from the imm */
    uint32_t ppf = 0; /* packets per frame: the PSN step between the first two frames */
    uint16_t next = 0; /* the counter at the start of the next frame */
    double t0 = 0.0, t1 = 0.0, tp = 0.0, gap = 0.0;
    struct ibv_wc wc[16];

    for (uint64_t spin = 1;; spin++) {
        int n = ibv_poll_cq(rcq, 16, wc);
        if (n < 0) {
            die("ibv_poll_cq");
        }
        for (int i = 0; i < n; i++) {
            if (wc[i].status != IBV_WC_SUCCESS || wc[i].opcode != IBV_WC_RECV_RDMA_WITH_IMM) {
                fprintf(stderr, "hsb-echo: receive completion status %s opcode %d\n",
                        ibv_wc_status_str(wc[i].status), wc[i].opcode);
                errors++;
                continue; /* the QP is in error: a new receive would only flush */
            }
            post_recvs(qp, 1);
            const uint32_t imm = ntohl(wc[i].imm_data);
            const uint32_t slot = (imm & 0xFFFu) % slots, p = imm >> 12;
            uint8_t *f = ring + (size_t)slot * pitch;
            const double t = now_s();
            uint32_t skipped = 0; /* frames whose WRITE_WITH_IMM never came */
            if (frames == 0) {
                /* the first frame sets where the counter is */
                memcpy(&next, f, sizeof(next));
                t0 = tp = t;
            }
            else {
                /* the imm holds 20 PSN bits, so a gap of 2^20 packets or more is undercounted */
                const uint32_t step = (p - psn) & 0xFFFFFu;
                ppf = ppf ? ppf : step;
                skipped = step > ppf ? step / ppf - 1 : 0;
                gap = t - t1 > gap ? t - t1 : gap;
            }
            lost += skipped;
            next = (uint16_t)(next + skipped * (frame_bytes / 2));
            int ok = 1;
            for (uint32_t o = 0; o < frame_bytes; o += CHECK_STRIDE) {
                const uint16_t want = (uint16_t)(next + o / 2), poison = (uint16_t)~want;
                uint16_t got;
                memcpy(&got, f + o, sizeof(got));
                if (got != want && ok && shown++ < 8) {
                    fprintf(stderr, "hsb-echo: slot %u byte %u: 0x%04x, expected 0x%04x\n", slot,
                            o, got, want);
                }
                ok &= got == want;
                memcpy(f + o, &poison, sizeof(poison));
            }
            bad += !ok;
            frames++;
            next = (uint16_t)(next + frame_bytes / 2);
            psn = p;
            t1 = t;
        }

        if ((spin & 0xFFFF) == 0 && frames && t1 - tp >= 1.0) {
            printf("hsb-echo: %.0f s: %" PRIu64 " frames, %.2f Gb/s, %" PRIu64 " lost, %" PRIu64
                   " bad\n",
                   t1 - t0, frames, (double)(frames - last) * frame_bytes * 8 / (t1 - tp) / 1e9,
                   lost, bad);
            fflush(stdout);
            tp = t1;
            last = frames;
        }
        if ((spin & 0xFFFFF) == 0) { /* session over when the controller hangs up */
            char b;
            ssize_t r = recv(fd, &b, 1, MSG_DONTWAIT);
            if (r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK)) {
                break;
            }
        }
    }

    const double secs = t1 - t0;
    printf("hsb-echo: stream: %" PRIu64 " frames of %u B in %.2f s (%.2f Gb/s), %" PRIu64
           " lost, %" PRIu64 " with bad data, %" PRIu64 " errors, longest gap %.3f ms\n",
           frames, frame_bytes, secs,
           secs > 0.0 ? (double)(frames - 1) * frame_bytes * 8 / secs / 1e9 : 0.0, lost, bad,
           errors, gap * 1e3);
    return lost + bad + errors;
}

int main(int argc, char **argv)
{
    const char *devname = NULL;
    int ib_port = 1, gid_index = 3, tcp_port = HSB_HS_PORT, cpu = -1, rt = 0, imm = 0, send = 0;
    int cuqr = 0, c;
    unsigned slots = 256, pitch = HSB_PAGE;

    while ((c = getopt(argc, argv, "d:i:g:p:s:z:c:rISf:")) != -1) {
        switch (c) {
        case 'd':
            devname = optarg;
            break;
        case 'i':
            ib_port = atoi(optarg);
            break;
        case 'g':
            gid_index = atoi(optarg);
            break;
        case 'p':
            tcp_port = atoi(optarg);
            break;
        case 's':
            slots = (unsigned)atoi(optarg);
            break;
        case 'z':
            pitch = (unsigned)atoi(optarg);
            break;
        case 'c':
            cpu = atoi(optarg);
            break;
        case 'r':
            rt = 1;
            break;
        case 'I':
            imm = 1;
            break;
        case 'S':
            send = 1;
            break;
        case 'f':
            if (strcmp(optarg, "bl16") && strcmp(optarg, "cuqr")) {
                fprintf(stderr, "hsb-echo: -f bl16 or -f cuqr\n");
                return 2;
            }
            cuqr = !strcmp(optarg, "cuqr");
            break;
        default:
            fprintf(stderr, "usage: hsb-echo -d <ibdev> [-i ib_port] [-g gid_index] [-p tcp_port] "
                            "[-s slots] [-z slot_size] [-c cpu] [-r] [-I | -S] [-f bl16|cuqr]\n");
            return 2;
        }
    }
    if (cuqr && !send) {
        imm = 1; /* a WRITE_WITH_IMM or a SEND's receive tells which slot a CUQR request is in */
    }
    if (imm && send) {
        fprintf(stderr, "hsb-echo: -I or -S, imm and send cannot be used together\n");
        return 2;
    }
    const int rq = imm || send; /* the requests take receives */
    if (!devname || slots == 0 || slots > 4096 || pitch == 0 || pitch % HSB_PAGE) {
        fprintf(stderr, "hsb-echo: -d <ibdev> is required; slots must be 1..4096 and the pitch a "
                        "multiple of %u\n",
                HSB_PAGE);
        return 2;
    }
    if (cpu >= 0) {
        cpu_set_t set;
        CPU_ZERO(&set);
        CPU_SET(cpu, &set);
        if (sched_setaffinity(0, sizeof(set), &set)) {
            die("sched_setaffinity");
        }
    }
    mlockall(MCL_CURRENT | MCL_FUTURE);
    if (rt) {
        struct sched_param sp = {.sched_priority = sched_get_priority_max(SCHED_FIFO)};
        if (sched_setscheduler(0, SCHED_FIFO, &sp)) {
            die("SCHED_FIFO");
        }
        /* the request holds while the file stays open, i.e. for the life of the process */
        int qos = open("/dev/cpu_dma_latency", O_RDWR);
        int32_t zero = 0;
        if (qos < 0 || write(qos, &zero, sizeof(zero)) != sizeof(zero)) {
            die("/dev/cpu_dma_latency");
        }
    }

    /* ---- device, GID (RoCE v2 over IPv4), MAC ------------------------------------- */
    /* mlx5: post every send through BlueFlame, and skip the provider's locks (one thread) */
    setenv("MLX5_POST_SEND_PREFER_BF", "1", 0);
    setenv("MLX5_SINGLE_THREADED", "1", 0);
    int ndev = 0;
    struct ibv_device **list = ibv_get_device_list(&ndev);
    struct ibv_context *ctx = NULL;
    for (int i = 0; list && i < ndev; i++) {
        if (!strcmp(ibv_get_device_name(list[i]), devname)) {
            ctx = ibv_open_device(list[i]);
        }
    }
    if (!ctx) {
        fprintf(stderr, "hsb-echo: no RDMA device %s\n", devname);
        return 1;
    }
    struct ibv_port_attr pattr;
    if (ibv_query_port(ctx, (uint8_t)ib_port, &pattr)) {
        die("ibv_query_port");
    }
    union ibv_gid gid;
    if (ibv_query_gid(ctx, (uint8_t)ib_port, gid_index, &gid)) {
        die("ibv_query_gid");
    }
    static const uint8_t v4prefix[12] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff};
    if (memcmp(gid.raw, v4prefix, 12)) {
        fprintf(stderr,
                "hsb-echo: GID %d of %s is not an IPv4 GID; pick the RoCE v2 IPv4 one (-g)\n",
                gid_index, devname);
        return 1;
    }
    uint32_t host_ip = ((uint32_t)gid.raw[12] << 24) | ((uint32_t)gid.raw[13] << 16) |
                       ((uint32_t)gid.raw[14] << 8) | gid.raw[15];

    char path[256], buf[64], netdev[64];
    snprintf(path, sizeof(path), "/sys/class/infiniband/%s/ports/%d/gid_attrs/types/%d", devname,
             ib_port, gid_index);
    if (read_sysfs(path, buf, sizeof(buf)) == 0 && !strstr(buf, "v2")) {
        fprintf(stderr, "hsb-echo: warning: GID %d is \"%s\", HSB speaks RoCE v2\n", gid_index,
                buf);
    }
    snprintf(path, sizeof(path), "/sys/class/infiniband/%s/ports/%d/gid_attrs/ndevs/%d", devname,
             ib_port, gid_index);
    if (read_sysfs(path, netdev, sizeof(netdev))) {
        die("netdev of the GID");
    }
    snprintf(path, sizeof(path), "/sys/class/net/%s/address", netdev);
    unsigned m[6];
    if (read_sysfs(path, buf, sizeof(buf)) ||
        sscanf(buf, "%x:%x:%x:%x:%x:%x", &m[0], &m[1], &m[2], &m[3], &m[4], &m[5]) != 6) {
        die("netdev MAC");
    }

    /* ---- PD, CQs, UC QP, ring at IOVA 0 --------------------------------------------- */
    struct ibv_pd *pd = ibv_alloc_pd(ctx);
    const unsigned recvs = imm ? MAX_RECV : send ? slots : 1; /* a plain WRITE takes none */
    struct ibv_cq *rcq = ibv_create_cq(ctx, (int)recvs * 2, NULL, NULL, 0);
    struct ibv_cq *scq = ibv_create_cq(ctx, MAX_SEND * 2, NULL, NULL, 0);
    if (!pd || !rcq || !scq) {
        die("pd/cq");
    }

    struct ibv_qp_init_attr qia = {
        .send_cq = scq,
        .recv_cq = rcq,
        .qp_type = IBV_QPT_UC,
        .sq_sig_all = 0,
        .cap = {.max_send_wr = MAX_SEND,
                .max_recv_wr = recvs,
                .max_send_sge = 1,
                .max_recv_sge = 1,
                .max_inline_data = 64},
    };
    struct ibv_qp *qp = ibv_create_qp(pd, &qia);
    if (!qp) {
        die("ibv_create_qp (UC)");
    }

    size_t ring_len = (size_t)slots * pitch;
    uint8_t *ring = aligned_alloc(4096, (ring_len + 4095) & ~(size_t)4095);
    if (!ring) {
        die("ring");
    }
    memset(ring, 0, ring_len);
    struct ibv_mr *mr =
        ibv_reg_mr_iova(pd, ring, ring_len, 0, IBV_ACCESS_LOCAL_WRITE | IBV_ACCESS_REMOTE_WRITE);
    if (!mr) {
        die("ibv_reg_mr_iova");
    }

    struct ibv_qp_attr a = {.qp_state = IBV_QPS_INIT,
                            .pkey_index = 0,
                            .port_num = (uint8_t)ib_port,
                            .qp_access_flags = IBV_ACCESS_REMOTE_WRITE};
    if (ibv_modify_qp(qp, &a,
                      IBV_QP_STATE | IBV_QP_PKEY_INDEX | IBV_QP_PORT | IBV_QP_ACCESS_FLAGS)) {
        die("QP -> INIT");
    }
    if (imm) {
        post_recvs(qp, MAX_RECV);
    }
    for (uint32_t s = 0; send && s < slots; s++) {
        post_slot_recv(qp, pitch, mr->lkey, s);
    }

    /* ---- handshake ------------------------------------------------------------------ */
    int ls = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in sa = {.sin_family = AF_INET,
                             .sin_port = htons((uint16_t)tcp_port),
                             .sin_addr.s_addr = htonl(INADDR_ANY)};
    if (bind(ls, (struct sockaddr *)&sa, sizeof(sa)) || listen(ls, 1)) {
        die("listen");
    }
    printf(
        "hsb-echo: %s port %d gid %d (%u.%u.%u.%u, %s), UC QP 0x%06x, ring %u x %u B rkey 0x%08x; "
        "waiting on tcp %d\n",
        devname, ib_port, gid_index, host_ip >> 24, (host_ip >> 16) & 255, (host_ip >> 8) & 255,
        host_ip & 255, netdev, qp->qp_num, slots, pitch, mr->rkey, tcp_port);
    fflush(stdout);
    int fd = accept(ls, NULL, NULL);
    if (fd < 0) {
        die("accept");
    }

    struct hsb_hs_host hi = {
        .magic = HSB_HS_MAGIC,
        .version = HSB_HS_VERSION,
        .qpn = qp->qp_num,
        .rkey = mr->rkey,
        .ring_iova = 0,
        .ring_pitch = pitch,
        .ring_slots = slots,
        .ip = host_ip,
        .op = send ? HSB_HS_OP_SEND : imm ? HSB_HS_OP_WRITE_IMM : HSB_HS_OP_WRITE,
        .frame = cuqr ? HSB_HS_FRAME_CUQR : HSB_HS_FRAME_BL16,
    };
    for (int i = 0; i < 6; i++) {
        hi.mac[i] = (uint8_t)m[i];
    }
    struct hsb_hs_fpga fo;
    if (write_full(fd, &hi, sizeof(hi)) || read_full(fd, &fo, sizeof(fo)) ||
        fo.magic != HSB_HS_MAGIC || fo.version != HSB_HS_VERSION) {
        fprintf(stderr, "hsb-echo: bad handshake\n");
        return 1;
    }
    const int sink = fo.reply_bytes == 0; /* hsbctl stream: frames come in, nothing goes back */
    if (sink && (!imm || cuqr)) {
        fprintf(stderr, "hsb-echo: the controller streams frames; that needs -I and -f bl16\n");
        return 1;
    }
    if (fo.reply_bytes > 64 || fo.frame_bytes > pitch ||
        (cuqr && fo.reply_bytes < sizeof(struct cuqr_response))) {
        fprintf(stderr, "hsb-echo: controller asks for %u-byte replies / %u-byte frames\n",
                fo.reply_bytes, fo.frame_bytes);
        return 1;
    }

    /* ---- UC: RTR (to HSB sensor-TX QP) and RTS; no RC-only attributes ---------------- */
    memset(&a, 0, sizeof(a));
    a.qp_state = IBV_QPS_RTR;
    a.path_mtu = pattr.active_mtu;
    a.dest_qp_num = fo.qpn;
    a.rq_psn = 0;
    a.ah_attr.is_global = 1;
    a.ah_attr.port_num = (uint8_t)ib_port;
    a.ah_attr.grh.sgid_index = (uint8_t)gid_index;
    a.ah_attr.grh.hop_limit = 64;
    memcpy(a.ah_attr.grh.dgid.raw, v4prefix, 12);
    a.ah_attr.grh.dgid.raw[12] = (uint8_t)(fo.ip >> 24);
    a.ah_attr.grh.dgid.raw[13] = (uint8_t)(fo.ip >> 16);
    a.ah_attr.grh.dgid.raw[14] = (uint8_t)(fo.ip >> 8);
    a.ah_attr.grh.dgid.raw[15] = (uint8_t)fo.ip;
    if (ibv_modify_qp(
            qp, &a, IBV_QP_STATE | IBV_QP_AV | IBV_QP_PATH_MTU | IBV_QP_DEST_QPN | IBV_QP_RQ_PSN)) {
        die("QP -> RTR");
    }
    memset(&a, 0, sizeof(a));
    a.qp_state = IBV_QPS_RTS;
    a.sq_psn = 0;
    if (ibv_modify_qp(qp, &a, IBV_QP_STATE | IBV_QP_SQ_PSN)) {
        die("QP -> RTS");
    }

    struct hsb_hs_ready rd = {.magic = HSB_HS_MAGIC, .qp_state = IBV_QPS_RTS};
    if (write_full(fd, &rd, sizeof(rd))) {
        die("handshake ready");
    }
    printf("hsb-echo: session up, replies to %u.%u.%u.%u QP %u, %u-byte frames, %u-byte "
           "replies%s\n",
           fo.ip >> 24, (fo.ip >> 16) & 255, (fo.ip >> 8) & 255, fo.ip & 255, fo.qpn,
           fo.frame_bytes, fo.reply_bytes, cuqr ? ", CUQR" : sink ? ", stream" : "");
    fflush(stdout);

    if (sink) {
        return stream_sink(fd, qp, rcq, ring, slots, pitch, fo.frame_bytes) ? 1 : 0;
    }

    /* ---- echo loop ------------------------------------------------------------------- */
    uint64_t served = 0, recvd = 0, errors = 0, rejected = 0;
    unsigned inflight = 0;         /* sends posted and not yet known complete */
    uint32_t slot = 0, expect = 1; /* hwhs stamps seq 1 in the first round after its reset */
    struct ibv_wc wc[16];

    for (uint64_t spin = 0;; spin++) {
        if (!cuqr && seq_at(ring, pitch, slot, fo.seq_off) == expect) {
            __atomic_thread_fence(__ATOMIC_ACQUIRE);

            /* reply: the slot's first reply_bytes, inline; every SIGNAL_EVERY-th send signaled */
            int sig = (served + 1) % SIGNAL_EVERY == 0;
            struct ibv_sge sge = {.addr = (uintptr_t)(ring + (size_t)slot * pitch),
                                  .length = fo.reply_bytes,
                                  .lkey = mr->lkey};
            struct ibv_send_wr wr = {.wr_id = served,
                                     .sg_list = &sge,
                                     .num_sge = 1,
                                     .opcode = IBV_WR_SEND,
                                     .send_flags = IBV_SEND_INLINE | (sig ? IBV_SEND_SIGNALED : 0)};
            struct ibv_send_wr *bad;
            while (inflight >= MAX_SEND) {
                reap_send(scq, &inflight, &errors); /* only if idle reaping fell behind */
            }
            if (ibv_post_send(qp, &wr, &bad)) {
                die("ibv_post_send");
            }
            inflight++;
            served++;
            slot = (slot + 1) % slots;
            expect++;
            continue;
        }

        /* Idle. A CUQR request arrives as the receive completion polled just below, so the spin
           goes straight to that poll without a pause. */
        if (!cuqr) {
            cpu_relax();
        }

        /* Receive completions, one per WRITE_WITH_IMM or SEND: due after each reply */
        if (rq && (cuqr || recvd < served || (spin & 0x1FFF) == 0)) {
            int n = ibv_poll_cq(rcq, 16, wc);
            if (n < 0) {
                die("ibv_poll_cq");
            }
            for (int i = 0; i < n; i++) {
                /* the slot this request is in */
                uint32_t s =
                    send ? (uint32_t)wc[i].wr_id : (ntohl(wc[i].imm_data) & 0xFFFu) % slots;
                if (wc[i].status != IBV_WC_SUCCESS ||
                    wc[i].opcode != (send ? IBV_WC_RECV : IBV_WC_RECV_RDMA_WITH_IMM)) {
                    fprintf(stderr, "hsb-echo: receive completion status %s opcode %d\n",
                            ibv_wc_status_str(wc[i].status), wc[i].opcode);
                    errors++;
                }
                else if (cuqr) {
                    /* the request is in memory once its completion is seen */
                    int sig = (served + 1) % SIGNAL_EVERY == 0;
                    while (inflight >= MAX_SEND) {
                        reap_send(scq, &inflight, &errors);
                    }
                    if (reply_cuqr(qp, ring + (size_t)s * pitch, fo.frame_bytes, fo.reply_bytes,
                                   served, sig)) {
                        rejected++;
                    }
                    inflight++;
                    served++;
                }
                else if (++recvd > served && seq_at(ring, pitch, slot, fo.seq_off) != expect) {
                    slot = s;
                    expect = seq_at(ring, pitch, slot, fo.seq_off);
                }
                if (wc[i].status != IBV_WC_SUCCESS) {
                    /* the QP is in error: a new receive would only flush */
                }
                else if (send) {
                    post_slot_recv(qp, pitch, mr->lkey, s);
                }
                else {
                    post_recvs(qp, 1);
                }
            }
        }
        if (inflight >= SIGNAL_EVERY) {
            reap_send(scq, &inflight, &errors);
        }

        if ((spin & 0xFFFFF) == 0) { /* session over when the controller hangs up */
            char b;
            ssize_t r = recv(fd, &b, 1, MSG_DONTWAIT);
            if (r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK)) {
                break;
            }
        }
    }

    printf("hsb-echo: session closed after %" PRIu64 " replies, %" PRIu64 " errors\n", served,
           errors);
    if (cuqr) {
        printf("hsb-echo: %" PRIu64 " CUQR requests answered with status -1\n", rejected);
    }
    close(fd);
    close(ls);
    ibv_destroy_qp(qp);
    ibv_dereg_mr(mr);
    ibv_destroy_cq(scq);
    ibv_destroy_cq(rcq);
    ibv_dealloc_pd(pd);
    ibv_close_device(ctx);
    ibv_free_device_list(list);
    free(ring);
    return errors ? 1 : 0;
}
