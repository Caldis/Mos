#ifndef MOS_SCROLL_SCENE_STATE_H
#define MOS_SCROLL_SCENE_STATE_H

#include <stdbool.h>
#include <stdint.h>

uint64_t MosScrollSceneRead(void);
void MosScrollSceneSetGlobal(bool active);
void MosScrollSceneSetRegion(uint64_t revision);

#endif
