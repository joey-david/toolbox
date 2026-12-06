#ifndef CMEDIAPIPE_H
#define CMEDIAPIPE_H

// C bridge to Google's MediaPipe Tasks C API (libmediapipe.dylib 0.10.x),
// loaded at runtime with dlopen. Derived from MacGaze (MIT, see
// third_party/MacGaze-LICENSE); extended to return face blendshapes so the
// wink detector can use eyeBlinkLeft / eyeBlinkRight.

#include <stdint.h>
#include <stdbool.h>

typedef void* MPFaceLandmarkerHandle;

#define CMP_MAX_BLENDSHAPES 64
#define CMP_NAME_LEN 32

typedef struct {
    int success;
    int landmark_count;
    float* landmarks;    // landmark_count * 3 floats (x, y, z), normalized
    int has_transform;
    float transform[16]; // 4x4 column-major facial transformation matrix
    int blendshape_count;
    float blendshape_scores[CMP_MAX_BLENDSHAPES];
    char blendshape_names[CMP_MAX_BLENDSHAPES][CMP_NAME_LEN];
} MPFaceLandmarkerResult;

/// Loads the dylib (once) from `dylib_path`. Returns 0 on success,
/// -1 if dlopen failed, -2 if symbols are missing.
int cmp_load_library(const char* dylib_path);

/// 0 = CPU (XNNPACK), 1 = GPU. Applies to landmarkers created afterwards.
void cmp_set_delegate(int delegate);

/// Creates a VIDEO-mode face landmarker with blendshapes + transform output.
MPFaceLandmarkerHandle cmp_face_landmarker_create(const char* model_path, int* out_status);
void cmp_face_landmarker_close(MPFaceLandmarkerHandle handle);

/// Runs detection on tightly packed RGB888 data. Timestamps must increase.
int cmp_face_landmarker_detect_video(
    MPFaceLandmarkerHandle handle,
    const uint8_t* rgb_data,
    int width,
    int height,
    int64_t timestamp_ms,
    MPFaceLandmarkerResult* out_result
);

void cmp_face_landmarker_free_result(MPFaceLandmarkerResult* result);

#endif /* CMEDIAPIPE_H */
