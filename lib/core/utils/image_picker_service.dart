import 'dart:io';
import 'dart:isolate';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fpdart/fpdart.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:secbizcard/core/errors/failure.dart';

part 'image_picker_service.g.dart';

@riverpod
ImagePickerService imagePickerService(Ref ref) {
  return ImagePickerService(ImagePicker());
}

class ImagePickerService {
  final ImagePicker _picker;

  ImagePickerService(this._picker);

  /// Picks an image from the gallery
  Future<Either<Failure, File>> pickImageFromGallery() async {
    try {
      final XFile? image = await _picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 1024,
        maxHeight: 1024,
        imageQuality: 85,
      );

      if (image == null) {
        return left(const GeneralFailure('No image selected'));
      }

      final compressedImage = await compressImage(File(image.path));
      return compressedImage;
    } catch (e) {
      return left(GeneralFailure(e.toString()));
    }
  }

  /// Picks an image from the camera
  Future<Either<Failure, File>> pickImageFromCamera() async {
    try {
      final XFile? image = await _picker.pickImage(
        source: ImageSource.camera,
        maxWidth: 1024,
        maxHeight: 1024,
        imageQuality: 85,
      );

      if (image == null) {
        return left(const GeneralFailure('No image captured'));
      }

      final compressedImage = await compressImage(File(image.path));
      return compressedImage;
    } catch (e) {
      return left(GeneralFailure(e.toString()));
    }
  }

  /// Compresses an image off the main isolate to reduce file size.
  Future<Either<Failure, File>> compressImage(File imageFile) async {
    try {
      final path = imageFile.path;
      final compressed = await Isolate.run(() async {
        final bytes = await File(path).readAsBytes();
        final image = img.decodeImage(bytes);
        if (image == null) return null;

        // Resize if needed (max 1024x1024)
        img.Image resized = image;
        if (image.width > 1024 || image.height > 1024) {
          resized = img.copyResize(
            image,
            width: image.width > image.height ? 1024 : null,
            height: image.height > image.width ? 1024 : null,
          );
        }

        return img.encodeJpg(resized, quality: 85);
      });

      if (compressed == null) {
        return left(const GeneralFailure('Failed to decode image'));
      }

      // Save to temporary file (single reusable path to avoid temp-dir accumulation)
      final tempDir = await getTemporaryDirectory();
      final tempFile = File('${tempDir.path}/compressed_upload.jpg');
      await tempFile.writeAsBytes(compressed);

      return right(tempFile);
    } catch (e) {
      return left(GeneralFailure(e.toString()));
    }
  }
}
