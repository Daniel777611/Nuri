// Exact logical placements from the coordinator-approved Figma48 shadow exports.
// PNG alpha already contains cast, penumbra, ambient and foot contact; do not re-transform it.
export const SCENE48 = {
  "welcome": {
    "Morning": {
      "shadow": {
        "left": 0,
        "top": 292.286865234375,
        "width": 402,
        "height": 381.47320556640625
      },
      "actor": {
        "left": 88,
        "top": 282,
        "width": 254.2373046875,
        "height": 340.0000305175781
      }
    },
    "Afternoon": {
      "shadow": {
        "left": 11.74285888671875,
        "top": 292.286865234375,
        "width": 390.25714111328125,
        "height": 381.47320556640625
      },
      "actor": {
        "left": 88,
        "top": 282,
        "width": 254.2373046875,
        "height": 340.0000305175781
      }
    },
    "Night": {
      "shadow": {
        "left": 11.74285888671875,
        "top": 292.286865234375,
        "width": 390.25714111328125,
        "height": 381.47320556640625
      },
      "actor": {
        "left": 88,
        "top": 282,
        "width": 254.2373046875,
        "height": 340.0000305175781
      }
    }
  },
  "home": {
    "Morning": {
      "shadow": {
        "left": 0,
        "top": 282,
        "width": 378,
        "height": 332
      },
      "actor": {
        "left": 90.3673095703125,
        "top": 273.04736328125,
        "width": 221.2653045654297,
        "height": 295.90545654296875
      }
    },
    "Afternoon": {
      "shadow": {
        "left": 24,
        "top": 282,
        "width": 354,
        "height": 332
      },
      "actor": {
        "left": 90.367431640625,
        "top": 273.04736328125,
        "width": 221.2653045654297,
        "height": 295.90545654296875
      }
    },
    "Night": {
      "shadow": {
        "left": 24,
        "top": 282,
        "width": 378,
        "height": 332
      },
      "actor": {
        "left": 90.367431640625,
        "top": 273.04736328125,
        "width": 221.2653045654297,
        "height": 295.90545654296875
      }
    }
  }
} as const;

/** Keep the original mascot in the space between the carousel and chat card
 * on short in-app browsers and wide desktop windows. Native retains Figma coordinates. */
export function webHomeSceneFit(width: number, height: number) {
  if (width <= 520 && height >= 780) return null;
  const scale = Math.min(width / 402, 1.15);
  if (!(scale > 0)) return null;
  const memoTop = height - 273;
  const actorHeight = Math.min(295.90546 * scale, Math.max(102, memoTop - 258 + 17));
  const ratio = actorHeight / 295.90546;
  const actorWidth = 221.2653 * ratio;
  const actorLeft = (width - actorWidth) / 2 + (width <= 520 ? 12 : 18);
  const actorTop = Math.max(250, memoTop - actorHeight + 16);
  return {
    scale,
    actor: {left:actorLeft/scale,top:actorTop/scale,width:actorWidth/scale,height:actorHeight/scale},
    shadow: {left:(actorLeft-109.36735*ratio)/scale,top:(actorTop+8.95*ratio)/scale,width:395*ratio/scale,height:332*ratio/scale},
  };
}
