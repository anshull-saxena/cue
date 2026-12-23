// Local speech recognition for Cue, in a process of its own.
//
// It talks only over the two pipes it was started with: there is no port, no socket and no file with sound in it.
// It ends when its input ends, so it can never outlive the app, also when the app crashes.
//
// Every message is [u32 length][u8 type][payload], little-endian; the length counts the type and the payload.
//   in   'T'  u32 id, u8 mode, u8 threshold (percent), u16 n + languages "en,hi", u16 n + prompt, PCM16 mono 16 kHz
//        'C'  u32 id                        cancel a transcription, also one that is still waiting
//        'V'  u32 stream, PCM16             speech probability of a piece of sound; a new stream starts afresh
//   out  'r'  u32 load ms                   ready
//        't'  u32 id, u8 status, u32 ms, u8 n + language, text
//        'v'  u32 stream, f32 probability per 512 samples
//        'e'  reason                        cannot start; the process ends
// Nothing that was said is ever logged.

#include "whisper.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {

constexpr int kRate = WHISPER_SAMPLE_RATE;
constexpr uint32_t kMaxMessage = 64u << 20;
enum Status : uint8_t { kText = 0, kEmpty = 1, kFailed = 2, kCancelled = 3 };
enum Mode : uint8_t { kFast = 0, kBalanced = 1, kAccurate = 2 };

int g_out = -1;
std::mutex g_out_lock;

bool read_all(int fd, void * to, size_t n) {
    auto * p = static_cast<uint8_t *>(to);
    while (n > 0) {
        const ssize_t got = read(fd, p, n);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return false;
        p += got;
        n -= size_t(got);
    }
    return true;
}

void write_message(char type, const std::vector<uint8_t> & payload) {
    std::vector<uint8_t> all(5 + payload.size());
    const uint32_t length = uint32_t(payload.size() + 1);
    memcpy(all.data(), &length, 4);
    all[4] = uint8_t(type);
    if (!payload.empty()) memcpy(all.data() + 5, payload.data(), payload.size());
    std::lock_guard<std::mutex> guard(g_out_lock);
    size_t done = 0;
    while (done < all.size()) {
        const ssize_t n = write(g_out, all.data() + done, all.size() - done);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) _exit(0); // The app is gone.
        done += size_t(n);
    }
}

template <typename T> void put(std::vector<uint8_t> & to, T value) {
    const auto * p = reinterpret_cast<const uint8_t *>(&value);
    to.insert(to.end(), p, p + sizeof(T));
}

[[noreturn]] void give_up(const char * reason) {
    write_message('e', std::vector<uint8_t>(reason, reason + strlen(reason)));
    _exit(1);
}

/// Reads fields one after another and never past the end.
struct Reader {
    const std::vector<uint8_t> & data;
    size_t at = 0;
    bool ok = true;

    template <typename T> T take() {
        T value{};
        if (at + sizeof(T) > data.size()) { ok = false; return value; }
        memcpy(&value, data.data() + at, sizeof(T));
        at += sizeof(T);
        return value;
    }
    std::string text() {
        const auto n = take<uint16_t>();
        if (!ok || at + n > data.size()) { ok = false; return {}; }
        std::string s(reinterpret_cast<const char *>(data.data() + at), n);
        at += n;
        return s;
    }
    std::vector<float> samples() {
        const size_t n = (data.size() - at) / 2;
        std::vector<float> out(n);
        for (size_t i = 0; i < n; i++) {
            int16_t s;
            memcpy(&s, data.data() + at + i * 2, 2);
            out[i] = float(s) / 32768.0f;
        }
        at = data.size();
        return out;
    }
};

struct Job {
    uint32_t id;
    uint8_t mode;
    float threshold;
    std::vector<std::string> languages;
    std::string prompt;
    std::vector<float> samples;
};

std::mutex g_jobs_lock;
std::condition_variable g_jobs_ready;
std::deque<Job> g_jobs;
std::set<uint32_t> g_cancelled;
uint32_t g_running = 0;
std::atomic<bool> g_abort{false};

double now_ms() {
    using namespace std::chrono;
    return duration<double, std::milli>(steady_clock::now().time_since_epoch()).count();
}

void reply(uint32_t id, Status status, double ms, const std::string & language, const std::string & text) {
    std::vector<uint8_t> out;
    put(out, id);
    put(out, uint8_t(status));
    put(out, uint32_t(ms));
    put(out, uint8_t(std::min<size_t>(language.size(), 255)));
    out.insert(out.end(), language.begin(), language.end());
    out.insert(out.end(), text.begin(), text.end());
    write_message('t', out);
}

/// Cuts away the quiet before and after what was said. False when nothing in it is speech: Whisper would make words up.
bool keep_speech(whisper_vad_context * vad, float threshold, std::vector<float> & samples) {
    auto params = whisper_vad_default_params();
    params.threshold = threshold;
    params.min_speech_duration_ms = 90;
    params.min_silence_duration_ms = 200;
    params.speech_pad_ms = 200;
    auto * segments = whisper_vad_segments_from_samples(vad, params, samples.data(), int(samples.size()));
    if (!segments) return true;
    const int n = whisper_vad_segments_n_segments(segments);
    if (n == 0) {
        whisper_vad_free_segments(segments);
        return false;
    }
    // In hundredths of a second.
    const float first = whisper_vad_segments_get_segment_t0(segments, 0) / 100.0f;
    const float last = whisper_vad_segments_get_segment_t1(segments, n - 1) / 100.0f;
    whisper_vad_free_segments(segments);
    const size_t from = std::min(samples.size(), size_t(std::max(0.0f, first - 0.1f) * kRate));
    const size_t to = std::min(samples.size(), size_t((last + 0.2f) * kRate));
    if (to > from) samples = std::vector<float>(samples.begin() + long(from), samples.begin() + long(to));
    return true;
}

/// The likeliest of the languages the user speaks. Without this a Hindi sentence is easily taken for Urdu, and an Indian
/// accent for Welsh.
std::string pick_language(whisper_context * whisper, const Job & job, int threads) {
    if (job.languages.size() == 1) return job.languages[0];
    if (whisper_pcm_to_mel(whisper, job.samples.data(), int(job.samples.size()), threads) != 0) return "auto";
    std::vector<float> odds(size_t(whisper_lang_max_id()) + 1, 0.0f);
    const int best = whisper_lang_auto_detect(whisper, 0, threads, odds.data());
    if (best < 0) return "auto";
    if (job.languages.empty()) return whisper_lang_str(best);
    std::string chosen = job.languages[0];
    float top = -1;
    for (const auto & language : job.languages) {
        const int id = whisper_lang_id(language.c_str());
        if (id >= 0 && size_t(id) < odds.size() && odds[size_t(id)] > top) {
            top = odds[size_t(id)];
            chosen = language;
        }
    }
    return chosen;
}

/// Whisper writes sounds as "[BLANK_AUDIO]", "(music)" or "*coughs*". Those are no words.
std::string clean(const std::string & raw) {
    std::string out;
    char closing = 0;
    for (const char c : raw) {
        if (closing) {
            if (c == closing) closing = 0;
            continue;
        }
        if (c == '[') closing = ']';
        else if (c == '(') closing = ')';
        else if (c == '*') closing = '*';
        else out += c == '\n' ? ' ' : c;
    }
    const auto from = out.find_first_not_of(" \t");
    if (from == std::string::npos) return {};
    out = out.substr(from, out.find_last_not_of(" \t") - from + 1);
    const bool has_word = std::any_of(out.begin(), out.end(), [](unsigned char c) { return c >= 0x80 || isalnum(c); });
    return has_word ? out : std::string();
}

void transcribe(whisper_context * whisper, whisper_vad_context * vad, int threads, Job job) {
    const double began = now_ms();
    if (job.samples.empty() || !keep_speech(vad, job.threshold, job.samples)) return reply(job.id, kEmpty, now_ms() - began, "", "");
    const double seconds = double(job.samples.size()) / kRate;
    // Whisper refuses less than a second.
    job.samples.resize(std::max(job.samples.size() + size_t(kRate / 5), size_t(kRate * 11 / 10)), 0.0f);
    const std::string language = pick_language(whisper, job, threads);
    if (g_abort) return reply(job.id, kCancelled, now_ms() - began, "", "");

    auto params = whisper_full_default_params(job.mode == kAccurate ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY);
    params.n_threads = threads;
    params.greedy.best_of = 1;
    params.beam_search.beam_size = 5;
    params.no_context = true;
    params.no_timestamps = seconds < 29;
    params.suppress_nst = true;
    params.print_progress = params.print_realtime = params.print_timestamps = params.print_special = false;
    params.language = language.c_str();
    params.translate = false;
    params.initial_prompt = job.prompt.empty() ? nullptr : job.prompt.c_str();
    // The encoder looks at 30 seconds whatever is said, 1500 steps of it. A short command does not need them all.
    if (job.mode == kFast && seconds < 20) params.audio_ctx = std::max(512, int(seconds * 50) + 192);
    params.abort_callback = [](void *) { return g_abort.load(); };
    const int result = whisper_full(whisper, params, job.samples.data(), int(job.samples.size()));
    if (g_abort) return reply(job.id, kCancelled, now_ms() - began, "", "");
    if (result != 0) return reply(job.id, kFailed, now_ms() - began, "", "");
    std::string text;
    for (int i = 0; i < whisper_full_n_segments(whisper); i++) text += whisper_full_get_segment_text(whisper, i);
    text = clean(text);
    reply(job.id, text.empty() ? kEmpty : kText, now_ms() - began, language, text);
}

std::vector<std::string> split(const std::string & list) {
    std::vector<std::string> out;
    size_t from = 0;
    while (from < list.size()) {
        const size_t to = std::min(list.find(',', from), list.size());
        const std::string one = list.substr(from, to - from);
        if (whisper_lang_id(one.c_str()) >= 0) out.push_back(one);
        from = to + 1;
    }
    return out;
}

} // namespace

int main(int argc, char ** argv) {
    // Whatever a library prints must not get between the messages.
    g_out = dup(STDOUT_FILENO);
    const int nowhere = open("/dev/null", O_WRONLY);
    dup2(nowhere, STDOUT_FILENO);
    signal(SIGPIPE, SIG_IGN);
    whisper_log_set([](ggml_log_level, const char *, void *) {}, nullptr);

    std::string model_path, vad_path;
    for (int i = 1; i + 1 < argc; i += 2) {
        if (!strcmp(argv[i], "--model")) model_path = argv[i + 1];
        if (!strcmp(argv[i], "--vad")) vad_path = argv[i + 1];
    }
    if (model_path.empty() || vad_path.empty()) give_up("usage");

    const int threads = std::max(2u, std::min(4u, std::thread::hardware_concurrency() / 2));
    const double began = now_ms();
    auto vad_params = whisper_vad_default_context_params();
    vad_params.n_threads = 1;
    vad_params.use_gpu = false;
    // One for whole sentences and one that follows the microphone; they run at the same time.
    auto * sentence_vad = whisper_vad_init_from_file_with_params(vad_path.c_str(), vad_params);
    auto * live_vad = whisper_vad_init_from_file_with_params(vad_path.c_str(), vad_params);
    if (!sentence_vad || !live_vad) give_up("vad");
    auto context_params = whisper_context_default_params();
    context_params.use_gpu = true;
    context_params.flash_attn = true;
    auto * whisper = whisper_init_from_file_with_params(model_path.c_str(), context_params);
    if (!whisper) give_up("model");
    {
        // The first run compiles the Metal pipelines, so it is taken now and not from the first sentence.
        std::vector<float> quiet(size_t(kRate * 11 / 10), 0.0f);
        auto params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
        params.n_threads = threads;
        params.language = "en";
        params.max_tokens = 1;
        // As for a short command. The language of the first sentence is then found with this size too, not with 30 seconds.
        params.audio_ctx = 512;
        params.temperature_inc = 0;
        params.no_context = true;
        whisper_full(whisper, params, quiet.data(), int(quiet.size()));
    }
    std::vector<uint8_t> ready;
    put(ready, uint32_t(now_ms() - began));
    write_message('r', ready);

    std::thread([=] {
        while (true) {
            Job job;
            {
                std::unique_lock<std::mutex> lock(g_jobs_lock);
                g_running = 0;
                g_jobs_ready.wait(lock, [] { return !g_jobs.empty(); });
                job = std::move(g_jobs.front());
                g_jobs.pop_front();
                g_running = job.id;
                g_abort = g_cancelled.erase(job.id) > 0;
            }
            if (g_abort) reply(job.id, kCancelled, 0, "", "");
            else transcribe(whisper, sentence_vad, threads, std::move(job));
        }
    }).detach();

    uint32_t live_stream = 0;
    while (true) {
        uint32_t length = 0;
        // The app has closed the pipe or is gone.
        if (!read_all(STDIN_FILENO, &length, 4) || length == 0 || length > kMaxMessage) _exit(0);
        std::vector<uint8_t> body(length);
        if (!read_all(STDIN_FILENO, body.data(), length)) _exit(0);
        const char type = char(body[0]);
        Reader in{body, 1};
        if (type == 'T') {
            Job job;
            job.id = in.take<uint32_t>();
            job.mode = in.take<uint8_t>();
            job.threshold = float(std::clamp<int>(in.take<uint8_t>(), 5, 95)) / 100.0f;
            job.languages = split(in.text());
            job.prompt = in.text();
            if (!in.ok) { reply(job.id, kFailed, 0, "", ""); continue; }
            job.samples = in.samples();
            {
                std::lock_guard<std::mutex> lock(g_jobs_lock);
                g_jobs.push_back(std::move(job));
            }
            g_jobs_ready.notify_one();
        } else if (type == 'C') {
            const auto id = in.take<uint32_t>();
            std::lock_guard<std::mutex> lock(g_jobs_lock);
            if (g_running == id) g_abort = true;
            else if (std::any_of(g_jobs.begin(), g_jobs.end(), [&](const Job & j) { return j.id == id; })) g_cancelled.insert(id);
        } else if (type == 'V') {
            const auto stream = in.take<uint32_t>();
            if (stream != live_stream) whisper_vad_reset_state(live_vad);
            live_stream = stream;
            const auto samples = in.samples();
            std::vector<uint8_t> out;
            put(out, stream);
            if (!samples.empty() && whisper_vad_detect_speech_no_reset(live_vad, samples.data(), int(samples.size()))) {
                const float * odds = whisper_vad_probs(live_vad);
                for (int i = 0; i < whisper_vad_n_probs(live_vad); i++) put(out, odds[i]);
            }
            write_message('v', out);
        }
    }
}
