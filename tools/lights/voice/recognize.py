"""Voice command recognizer for `lightsd voice`. Started on demand by the Go gate and fed only short,
isolated utterances; stops itself after IDLE seconds without one, so nothing runs while the room is quiet.

Protocol (stdin/stdout): the gate writes "utt <n> <m>\\n", then n int16 LE samples at 16 kHz (the phrase)
and m more (speech in the second before it, if any). We answer one JSON line:
{"phrase", "lang", "conf", "voice", "action", "targets", "alone"}, or {"phrase": null, "heard", "conf", "voice"}.

When there was speech just before, the command only counts from a different voice: CAM++ speaker
embeddings (3D-Speaker, via sherpa-onnx) of both, compared by cosine distance.

Two Vosk small models (French, English) each restricted to the command grammar below, so they can only
hear a command or "[unk]"; the more confident one wins.
"""
import json, os, sys, select, time
from vosk import Model, KaldiRecognizer, SetLogLevel
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
IDLE = float(os.environ.get('VOICE_IDLE', 600))
MIN_CONF = float(os.environ.get('VOICE_MIN_CONF', 0.75))
# Cosine distance under which two stretches of speech are the same voice. On LibriSpeech voices through
# a simulated room (0.5-2 s before, 0.5-1.2 s command): same voice taken as new 7%, new voice missed 27%.
SAME_VOICE = float(os.environ.get('VOICE_SAME', 0.84))
SPEAKER_MODEL = '3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx'

# target words -> lamp ids in ~/.config/lights/bulbs.ini
FR_TARGETS = {'le lampadaire': ['lampadaire'],
              'le plafond': ['plafond'], 'le plafonnier': ['plafond'], 'la grosse ampoule': ['plafond'],
              'tout': None, 'la lumière': None}
# Everyday words that sound like a command; when one of these wins, nothing happens.
DECOYS = {'fr': ['attends', 'on y va', 'allez', 'oui', 'non', 'bon', 'allô', 'écoute', 'tiens', 'voilà', 'ouais', 'ah bon',
                 'en fait', 'la lumière du jour', "c'est", 'ça', 'je', 'tu', 'il', 'elle', 'est', 'pas', 'où', 'on', 'va',
                 'verra', 'mais', 'et', 'un', 'une', 'de', 'des', 'que', 'qui', 'quoi', 'lampe', 'four', 'mange'],
          'en': ['come on', 'hold on', 'go on', 'okay', 'oh', 'all', 'yes', 'no', 'one', 'of', 'turn', 'all right',
                 'right', 'alright', 'later', 'like', 'hi', 'it', 'i', 'am', 'is', 'not', 'now', 'see', 'you', 'got']}
# The grammar is a loop over these words, so no homophones of the command words (éteint, allumé) are listed:
# they would split the confidence. Verbs vs their own inflections (allume/allumer) still split it a little.
VERB_CONF = 0.45
EN_TARGETS = {'the lamp': ['lampadaire'], 'the floor lamp': ['lampadaire'],
              'the ceiling': ['plafond'], 'the ceiling light': ['plafond'], 'the big bulb': ['plafond'],
              'the lights': None, 'the light': None, 'everything': None}


def grammar():
    """phrase -> (lang, action, targets, alone). alone: a bare word, so it needs a second of quiet after it too."""
    g = {}
    for verb in ['allume', 'allumer']:
        g[verb] = ('fr', 'on', None, True)
        for t, ids in FR_TARGETS.items():
            g[f'{verb} {t}'] = ('fr', 'on', ids, False)
    for verb in ['éteins', 'éteindre']:
        g[verb] = ('fr', 'off', None, True)
        for t, ids in FR_TARGETS.items():
            g[f'{verb} {t}'] = ('fr', 'off', ids, False)
    g['lumière'] = ('fr', 'toggle', None, True)  # "lumières" sounds the same and would split the confidence
    g['on'] = ('en', 'on', None, True)
    g['off'] = ('en', 'off', None, True)
    for w in ['lights', 'light']:
        g[w] = ('en', 'toggle', None, True)
        g[f'{w} on'] = ('en', 'on', None, False)
        g[f'{w} off'] = ('en', 'off', None, False)
    for state in ['on', 'off']:
        for t, ids in EN_TARGETS.items():
            g[f'turn {state} {t}'] = ('en', state, ids, False)
            g[f'{t.removeprefix("the ")} {state}'] = ('en', state, ids, False)
    return g


GRAMMAR = grammar()


def recognizers():
    SetLogLevel(-1)
    out = {}
    for lang, name in [('fr', 'vosk-model-small-fr-0.22'), ('en', 'vosk-model-small-en-us-0.15')]:
        phrases = sorted(p for p, v in GRAMMAR.items() if v[0] == lang) + DECOYS[lang] + ['[unk]']
        out[lang] = (Model(os.path.join(HERE, 'models', name)), json.dumps(phrases, ensure_ascii=False))
    return out


def recognize(models, pcm):
    """The most confident hearing across both languages, command or decoy; only a command acts."""
    best = None
    for lang, (model, phrases) in models.items():
        rec = KaldiRecognizer(model, 16000, phrases)
        rec.SetWords(True)
        rec.AcceptWaveform(pcm)
        words = json.loads(rec.FinalResult()).get('result', [])
        while words and words[0]['word'] == '[unk]' and words[0]['end'] - words[0]['start'] < 0.3:
            words = words[1:]  # a breath or the attack of a vowel ("[unk] éteins")
        while words and words[-1]['word'] == '[unk]' and words[-1]['end'] - words[-1]['start'] < 0.3:
            words = words[:-1]
        text = ' '.join(w['word'] for w in words)
        if not words:
            continue
        if '[unk]' in text:  # partly not command words: report it, but it can't win
            if best is None:
                best = {'phrase': text, 'lang': lang, 'conf': 0.0}
            continue
        conf = min(w['conf'] / VERB_CONF * MIN_CONF if w['word'] in ('allume', 'allumer', 'éteins', 'éteindre') else w['conf'] for w in words)
        conf = min(conf, 1.0)
        if best is None or conf > best['conf'] or '[unk]' in best['phrase']:
            best = {'phrase': text, 'lang': lang, 'conf': round(conf, 3)}
    if best is None or best['phrase'] not in GRAMMAR or GRAMMAR[best['phrase']][0] != best['lang'] or best['conf'] < MIN_CONF:
        return {'phrase': None, 'heard': best and best['phrase'], 'conf': best and best['conf']}
    _, action, targets, alone = GRAMMAR[best['phrase']]
    return {**best, 'action': action, 'targets': targets, 'alone': alone}


_speaker = None


def voice_distance(a, b):
    """Cosine distance between the speakers of two int16 buffers; loads the embedding model on first use."""
    global _speaker
    if _speaker is None:
        import sherpa_onnx
        _speaker = sherpa_onnx.SpeakerEmbeddingExtractor(sherpa_onnx.SpeakerEmbeddingExtractorConfig(
            model=os.path.join(HERE, 'models', SPEAKER_MODEL), num_threads=1))
    vectors = []
    for pcm in (a, b):
        stream = _speaker.create_stream()
        stream.accept_waveform(16000, np.frombuffer(pcm, np.int16).astype(np.float32) / 32768)
        stream.input_finished()
        v = np.array(_speaker.compute(stream))
        vectors.append(v / np.linalg.norm(v))
    return float(1 - vectors[0] @ vectors[1])


def louder(pcm):
    """A room mic hears a voice across the room at about -53 dBFS, which Vosk takes for silence: bring the
    phrase's peak to -3 dBFS (at most +40 dB, so near-silence isn't turned into loud noise)."""
    x = np.frombuffer(pcm, np.int16).astype(np.float64)
    if not len(x):
        return pcm
    gain = min(10 ** (40 / 20), 32768 * 10 ** (-3 / 20) / (np.abs(x).max() + 1))
    return np.clip(x * gain, -32768, 32767).astype(np.int16).tobytes()


def answer(models, pcm, prior):
    samples = np.frombuffer(pcm, np.int16).astype(np.float64)
    result = recognize(models, louder(pcm))
    result['level'] = round(10 * np.log10((samples ** 2).mean() / 32768 ** 2 + 1e-12), 1) if len(samples) else None
    result['peak'] = round(20 * np.log10(np.abs(samples).max() / 32768 + 1e-12), 1) if len(samples) else None
    if result.get('phrase') and len(prior) >= 2 * 16000 * 0.3:
        result['voice'] = round(voice_distance(prior, pcm), 3)
        if result['voice'] < SAME_VOICE:  # the same voice was talking a moment ago: conversation
            result = {'phrase': None, 'heard': result['phrase'], 'conf': result['conf'], 'voice': result['voice']}
    return result


def main():
    started = time.time()
    models = recognizers()
    print(json.dumps({'ready': round(time.time() - started, 2)}), flush=True)
    stdin = sys.stdin.buffer
    while True:
        if not select.select([stdin], [], [], IDLE)[0]:
            return  # idle: the gate starts us again when someone speaks
        header = stdin.readline()
        if not header:
            return
        _, n, m = header.split()
        pcm, prior = stdin.read(2 * int(n)), stdin.read(2 * int(m))
        print(json.dumps(answer(models, pcm, prior), ensure_ascii=False), flush=True)


if __name__ == '__main__':
    if len(sys.argv) > 1:  # test: recognize.py file.wav...
        import wave
        models = recognizers()
        for f in sys.argv[1:]:
            with wave.open(f) as w:
                print(f, json.dumps(recognize(models, w.readframes(w.getnframes())), ensure_ascii=False))
    else:
        main()
