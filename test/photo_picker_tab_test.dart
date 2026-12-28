import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:nexus/core/attachment_pickers.dart';

void main() {
  test('Android photo picker uses the system Photos view, not Collections', () {
    final ImagePickerAndroid picker = ImagePickerAndroid();
    expect(picker.useAndroidPhotoPicker, isFalse);
    DeviceAttachmentPickers.preferPhotosViewFor(picker);
    expect(picker.useAndroidPhotoPicker, isTrue);
  });
}
