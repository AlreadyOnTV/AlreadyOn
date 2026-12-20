"""Keep the image on oneVPL while preserving Intel VA-API and OpenCL."""

import pathlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[2]


class IntelMediaStackTest(unittest.TestCase):
    def test_modern_qsv_vaapi_and_opencl_remain_available(self):
        dockerfile = (ROOT / 'deploy/base.Dockerfile').read_text()
        build, runtime = dockerfile.split('AS runtime-rootfs', 1)
        for feature in ('libvpl', 'vaapi', 'opencl'):
            self.assertIn(f'--enable-{feature}', build)
        for package in ('libvpl2', 'libmfx-gen1.2', 'intel-media-va-driver-non-free',
                        'i965-va-driver-shaders', 'intel-opencl-icd-legacy',
                        'intel-opencl-icd', 'ocl-icd-libopencl1'):
            self.assertIn(package, runtime.split())

    def test_legacy_media_sdk_is_not_built_or_bundled(self):
        dockerfile = (ROOT / 'deploy/base.Dockerfile').read_text()
        for legacy in ('Intel-Media-SDK', 'intel-legacy', 'libmfxhw64', '--enable-libmfx'):
            self.assertNotIn(legacy, dockerfile)


if __name__ == '__main__':
    unittest.main()
