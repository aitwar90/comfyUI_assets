import logging

import comfy.model_management as mm


class UnloadCLIPFromVRAM:
    """
    Zwolnienie konkretnego CLIP patchera z VRAM.
    Pozostawia obiekt CLIP i conditioning do dalszego użycia.
    """

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "clip": ("CLIP",),
                "positive": ("CONDITIONING",),
                "negative": ("CONDITIONING",),
            }
        }

    RETURN_TYPES = ("CLIP", "CONDITIONING", "CONDITIONING")
    RETURN_NAMES = ("clip", "positive", "negative")

    FUNCTION = "unload"
    CATEGORY = "SimpleBake/Memory"

    @staticmethod
    def _matches(candidate, target):
        if candidate is None:
            return False

        if candidate is target:
            return True

        try:
            return candidate.is_clone(target) or target.is_clone(candidate)
        except (AttributeError, TypeError):
            return False

    def unload(self, clip, positive, negative):
        patcher = getattr(clip, "patcher", None)

        if patcher is None:
            raise RuntimeError(
                "UnloadCLIPFromVRAM: CLIP nie posiada patchera."
            )

        mm.cleanup_models_gc()

        targets = [
            entry
            for entry in list(mm.current_loaded_models)
            if self._matches(entry.model, patcher)
        ]

        if not targets:
            logging.info(
                "[SimpleBake] CLIP nie znajduje się w rejestrze "
                "załadowanych modeli. Nie ma czego wyładowywać."
            )
            return (clip, positive, negative)

        devices = {entry.device for entry in targets}
        unloaded_count = 0

        for device in devices:
            if device.type == "cpu":
                continue

            current = list(mm.current_loaded_models)

            device_targets = [
                entry for entry in current
                if entry.device == device
                and self._matches(entry.model, patcher)
            ]

            if not device_targets:
                continue

            target_ids = {id(entry) for entry in device_targets}

            # Wszystkie pozostałe modele chronimy przed wyładowaniem.
            keep_loaded = [
                entry for entry in current
                if id(entry) not in target_ids
            ]

            unloaded = mm.free_memory(
                1e30,
                device,
                keep_loaded=keep_loaded,
            )

            unloaded_count += sum(
                1 for entry in unloaded
                if self._matches(entry.model, patcher)
            )

        remaining = [
            entry
            for entry in mm.current_loaded_models
            if self._matches(entry.model, patcher)
        ]

        if remaining:
            logging.warning(
                "[SimpleBake] Nie udało się całkowicie wyładować CLIP. "
                "Pozostało wpisów w rejestrze: %d",
                len(remaining),
            )
        else:
            logging.info(
                "[SimpleBake] CLIP wyładowany z VRAM. "
                "Usunięte wpisy: %d. Conditioning zachowane.",
                unloaded_count,
            )

        return (clip, positive, negative)


NODE_CLASS_MAPPINGS = {
    "UnloadCLIPFromVRAM": UnloadCLIPFromVRAM,
}

NODE_DISPLAY_NAME_MAPPINGS = {
    "UnloadCLIPFromVRAM": "Unload CLIP from VRAM",
}
