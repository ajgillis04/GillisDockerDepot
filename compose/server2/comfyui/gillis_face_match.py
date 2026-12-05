"""ComfyUI node that puts the real face from a chat photo back onto a FLUX.2 Klein edit.

Klein redraws the person, so the face comes out as a lookalike. This runs ReActor with
the HyperSwap model and CodeFormer after the edit: it takes the largest face from the
first attached photo that has one and swaps it onto the largest face in the result.

The edit is returned unchanged when the prompt asks to keep the AI face, when no photo
or no result has a face, when ReActor isn't installed, or when ReActor declines the image
(it returns a black square for images its NSFW check flags).
"""

import logging

import numpy as np

log = logging.getLogger("gillis_face_match")

SKIP_PHRASES = ("keep the ai face", "no face swap", "no face match")
SWAP_MODEL = "hyperswap_1a_256.onnx"
RESTORE_MODEL = "codeformer-v0.1.0.pth"


def _bgr(image):
    """First image of a ComfyUI batch as the BGR uint8 array insightface expects."""
    rgb = (image[0].detach().cpu().numpy() * 255).clip(0, 255).astype(np.uint8)
    return np.ascontiguousarray(rgb[:, :, ::-1])


class GillisFaceMatch:
    CATEGORY = "image"
    FUNCTION = "match"
    RETURN_TYPES = ("IMAGE",)

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {"image": ("IMAGE",), "text": ("STRING", {"forceInput": True})},
            "optional": {"image_1": ("IMAGE",), "image_2": ("IMAGE",), "image_3": ("IMAGE",)},
        }

    def match(self, image, text, image_1=None, image_2=None, image_3=None):
        if any(phrase in (text or "").lower() for phrase in SKIP_PHRASES):
            log.info("face match skipped: the prompt asks to keep the AI face")
            return (image,)

        import nodes  # ComfyUI's registry; ReActor is loaded by now.

        reactor = nodes.NODE_CLASS_MAPPINGS.get("ReActorFaceSwap")
        if reactor is None:
            log.warning("face match skipped: ReActor isn't installed")
            return (image,)
        from scripts.reactor_swapper import analyze_faces  # ReActor's own package

        source = next(
            (ref for ref in (image_1, image_2, image_3) if ref is not None and analyze_faces(_bgr(ref))),
            None,
        )
        if source is None:
            log.info("face match skipped: no attached photo has a face")
            return (image,)
        if not analyze_faces(_bgr(image)):
            log.info("face match skipped: the edit has no face")
            return (image,)

        swapped = reactor().execute(
            enabled=True,
            input_image=image,
            swap_model=SWAP_MODEL,
            detect_gender_source="no",
            detect_gender_input="no",
            source_faces_index="0",
            input_faces_index="0",
            console_log_level=1,
            face_restore_model=RESTORE_MODEL,
            face_restore_visibility=1.0,
            codeformer_weight=0.5,
            facedetection="retinaface_resnet50",
            source_image=source,
        )[0]

        if swapped.shape != image.shape or float(swapped.max()) == 0.0:
            log.warning("face match skipped: ReActor declined the image")
            return (image,)
        log.info("face match applied")
        return (swapped.to(image.device, dtype=image.dtype),)


NODE_CLASS_MAPPINGS = {"GillisFaceMatch": GillisFaceMatch}
NODE_DISPLAY_NAME_MAPPINGS = {"GillisFaceMatch": "Gillis Face Match"}
