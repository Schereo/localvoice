
import logging
import os
from pathlib import Path
import time

import state

logger = logging.getLogger("ctrlspeak")

class ModelLoadError(Exception):
    """Exception raised when model loading fails with user-friendly message."""
    pass


class ManagedModelUnavailable(ModelLoadError):
    """The selected model is not available in the verified local store."""


def resolve_managed_model(model_id):
    """Return the model directory the app verified (LOCALVOICE_MODEL_DIR).

    The app resolves the model in its Swift model store before it starts the
    service; the service never reads the store or downloads anything.
    """
    try:
        configured = os.environ.get("LOCALVOICE_MODEL_DIR")
        if not configured:
            raise ValueError("the app passed no model directory")
        path = Path(configured)
        if not path.is_absolute() or not path.is_dir():
            raise ValueError("the model directory is not an existing absolute directory")
        return path
    except Exception as exc:
        raise ManagedModelUnavailable(f"{model_id!r}: {exc}") from exc


def engine_path():
    """Return the engine helper the app chose for the model (LOCALVOICE_ENGINE)."""
    configured = os.environ.get("LOCALVOICE_ENGINE")
    if not configured:
        raise ModelLoadError("The LocalVoice engine helper is not configured.")
    engine = Path(configured)
    if engine.is_absolute() and engine.is_file() and os.access(engine, os.X_OK):
        return engine
    raise ModelLoadError("The configured LocalVoice engine helper is not executable.")


def get_model(*, managed_model_path=None):
    """
    Load model with progress tracking.

    Returns:
        The loaded model instance

    Raises:
        ModelLoadError: If model fails to load, with user-friendly error message
    """

    if managed_model_path is not None:
        from models.parakeet_coreml import (
            NEMOTRON_UNIFIED, NemotronUnifiedCoreMLModel, ParakeetCoreMLModel, VARIANTS,
        )

        if state.model_type in VARIANTS:
            model_class = (
                NemotronUnifiedCoreMLModel if state.model_type == NEMOTRON_UNIFIED else ParakeetCoreMLModel
            )
            state.stt_model = model_class(
                state.model_type, managed_model_path, worker=engine_path()
            )
        elif state.model_type.startswith("qwen3-asr-"):
            from models.qwen3_asr_mlx import Qwen3ASRMLXModel

            state.stt_model = Qwen3ASRMLXModel(managed_model_path, worker=engine_path())
        else:
            from models.whisper_cpp import WhisperCppModel

            state.stt_model = WhisperCppModel(managed_model_path, worker=engine_path())
        state.model_loaded = False
        return state.stt_model

    if state.stt_model is not None:
        return state.stt_model

    from models.factory import ModelFactory

    state.console.print("\n[bold yellow]Loading model... please wait[/bold yellow]")
    start_time = time.time()

    try:
        logger.info(f"Step 1: Creating {state.model_type} model instance...")
        try:
            state.stt_model = ModelFactory.get_model(model_type=state.model_type, device=state.device, verbose=state.DEBUG_MODE)
            logger.info("Model instance created successfully")
        except Exception as e:
            error_msg = str(e)
            logger.error(f"Error creating model instance: {error_msg}")
            state.console.print(f"[bold red]Error creating model instance: {error_msg}[/bold red]")
            if state.DEBUG_MODE:
                import traceback
                traceback.print_exc()
            raise ModelLoadError(error_msg)

        # MLX 0.32 streams are thread-local. MLX inference happens in
        # ctrlSPEAK's transcription worker, so weights must be loaded in that
        # same worker rather than here on the main thread.
        if state.stt_model.__class__.__name__ in {"ParakeetMLXModel"}:
            logger.info("Deferring MLX weight loading to the transcription worker thread.")
            state.model_loaded = False
            return state.stt_model

        logger.info("Step 2: Loading model weights...")
        try:
            state.stt_model.load_model()
            logger.info("Model weights loaded successfully")
        except Exception as e:
            error_msg = str(e)
            logger.error(f"Error loading model weights: {error_msg}")
            state.console.print(f"[bold red]Error loading model weights: {error_msg}[/bold red]")
            if state.DEBUG_MODE:
                import traceback
                traceback.print_exc()
            raise ModelLoadError(error_msg)

        end_time = time.time()
        state.model_loaded = True
        state.console.print(f"[bold green]Model loaded in {end_time - start_time:.2f} seconds. Ready to record![/bold green]")

        return state.stt_model
    except ModelLoadError:
        # Re-raise ModelLoadError as-is
        raise
    except Exception as e:
        error_msg = str(e)
        logger.error(f"Unexpected error in get_model: {error_msg}")
        state.console.print(f"[bold red]Unexpected error in get_model: {error_msg}[/bold red]")
        if state.DEBUG_MODE:
            import traceback
            traceback.print_exc()
        raise ModelLoadError(error_msg)
