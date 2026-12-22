defmodule MatterEx.Crypto.OperationalCertificateTest do
  use ExUnit.Case, async: true

  alias MatterEx.Crypto.{Certificate, OperationalCertificate}
  alias MatterEx.TestFabric

  # Test certificates from the Matter reference implementation, connectedhomeip
  # (src/credentials/tests/CHIPCert_test_vectors.cpp, Apache-2.0): the TLV form
  # and the X.509 DER form of each, in Base64.
  @vectors [
    {"Root01",
     """
      FTABCFNMRYJzYjUUJAIBNwMnFAEAAADKysrKGCYE7xcbJyYFbrW5TDcGJxQBAAAAysrKyhgkBwEkCAEwCUEEO4hG
      Dsloel0PO0s7E/zSmcL21QUdAD7knJkkz5j094DrIP03yNNYNH9fh9CMMhPlQK8RurkTfkk1TwxbY0PeYzcKNQEp
      ARgkAmAwBBTMEwivgs/uUF6yO1e/6GoxFmVTXzAFFMwTCK+Cz+5QXrI7V7/oajEWZVNfGDALQPfwCSaQSU5GyLHF
      y9GlCF4eZdQ2D5jpbE6OSV3F4hbQv6I9j1dHDYn92vA/BGSwro4flW1vZ6MRJDhYJGiXgKkY
     """,
     """
      MIIBnjCCAUOgAwIBAgIIU0xFgnNiNRQwCgYIKoZIzj0EAwIwIjEgMB4GCisGAQQBgqJ8AQQMEENBQ0FDQUNBMDAw
      MDAwMDEwHhcNMjAxMDE1MTQyMzQzWhcNNDAxMDE1MTQyMzQyWjAiMSAwHgYKKwYBBAGConwBBAwQQ0FDQUNBQ0Ew
      MDAwMDAwMTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABDuIRg7JaHpdDztLOxP80pnC9tUFHQA+5JyZJM+Y9PeA
      6yD9N8jTWDR/X4fQjDIT5UCvEbq5E35JNU8MW2ND3mOjYzBhMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQD
      AgEGMB0GA1UdDgQWBBTMEwivgs/uUF6yO1e/6GoxFmVTXzAfBgNVHSMEGDAWgBTMEwivgs/uUF6yO1e/6GoxFmVT
      XzAKBggqhkjOPQQDAgNJADBGAiEA9/AJJpBJTkbIscXL0aUIXh5l1DYPmOlsTo5JXcXiFtACIQC/oj2PV0cNif3a
      8D8EZLCujh+VbW9noxEkOFgkaJeAqQ==
     """},
    {"ICA01",
     """
      FTABCGnYao2A/I9dJAIBNwMnFAEAAADKysrKGCYE7xcbJyYFbrW5TDcGJxMDAAAAysrKyhgkBwEkCAEwCUEEX5T1
      fgsTyc/Plt/h/OeIjVZMwgnFXEUI5E3PFrouCWYvnuzxn0Cw6IoLKBXanuEKOhd8JR9DT1sPJjzn3mJ4xjcKNQEp
      ARgkAmAwBBREDMaSMcTLWzeUJCb4G74kt+80XDAFFMwTCK+Cz+5QXrI7V7/oajEWZVNfGDALQK24W11oy/02FA2M
      nRKQFMRfp8oZHzTZryQdtxc25g9EGZvAfH95W+2Boud9xTQldvag0UGY9GuRB0lCfC7tZZwY
     """,
     """
      MIIBnTCCAUOgAwIBAgIIadhqjYD8j10wCgYIKoZIzj0EAwIwIjEgMB4GCisGAQQBgqJ8AQQMEENBQ0FDQUNBMDAw
      MDAwMDEwHhcNMjAxMDE1MTQyMzQzWhcNNDAxMDE1MTQyMzQyWjAiMSAwHgYKKwYBBAGConwBAwwQQ0FDQUNBQ0Ew
      MDAwMDAwMzBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABF+U9X4LE8nPz5bf4fzniI1WTMIJxVxFCORNzxa6Lglm
      L57s8Z9AsOiKCygV2p7hCjoXfCUfQ09bDyY8595ieMajYzBhMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQD
      AgEGMB0GA1UdDgQWBBREDMaSMcTLWzeUJCb4G74kt+80XDAfBgNVHSMEGDAWgBTMEwivgs/uUF6yO1e/6GoxFmVT
      XzAKBggqhkjOPQQDAgNIADBFAiEArbhbXWjL/TYUDYydEpAUxF+nyhkfNNmvJB23FzbmD0QCIBmbwHx/eVvtgaLn
      fcU0JXb2oNFBmPRrkQdJQnwu7WWc
     """},
    {"Node01_01",
     """
      FTABCBjpaboOCJ4jJAIBNwMnEwMAAADKysrKGCYE7xcbJyYFbrW5TDcGJxEBAAEA3t7e3icVHQAAAAAAsPoYJAcB
      JAgBMAlBBLz2WA0tceFEFmUffDEbXvz5rsCowQr4CSeETCQPUajrI/oHRBOIh6wec8tyoFS2oNsGIqqAcHEBYxOx
      WWyFUs83CjUBKAEYJAIBNgMEAgQBGDAEFGlnyRL4o+aJVW+Jm2XXb1P6Zce2MAUURAzGkjHEy1s3lCQm+Bu+JLfv
      NFwYMAtAzm7zk8u8lPgO4pDLPD03MzW6uVkHc02Z04SmKjc7hITh1BoEwxQPqhnoormbDGHjPCfqkTlz5FtbxuOc
      Jw2sUxg=
     """,
     """
      MIIB4TCCAYagAwIBAgIIGOlpug4IniMwCgYIKoZIzj0EAwIwIjEgMB4GCisGAQQBgqJ8AQMMEENBQ0FDQUNBMDAw
      MDAwMDMwHhcNMjAxMDE1MTQyMzQzWhcNNDAxMDE1MTQyMzQyWjBEMSAwHgYKKwYBBAGConwBAQwQREVERURFREUw
      MDAxMDAwMTEgMB4GCisGAQQBgqJ8AQUMEEZBQjAwMDAwMDAwMDAwMUQwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNC
      AAS89lgNLXHhRBZlH3wxG178+a7AqMEK+AknhEwkD1Go6yP6B0QTiIesHnPLcqBUtqDbBiKqgHBxAWMTsVlshVLP
      o4GDMIGAMAwGA1UdEwEB/wQCMAAwDgYDVR0PAQH/BAQDAgeAMCAGA1UdJQEB/wQWMBQGCCsGAQUFBwMCBggrBgEF
      BQcDATAdBgNVHQ4EFgQUaWfJEvij5olVb4mbZddvU/plx7YwHwYDVR0jBBgwFoAURAzGkjHEy1s3lCQm+Bu+JLfv
      NFwwCgYIKoZIzj0EAwIDSQAwRgIhAM5u85PLvJT4DuKQyzw9NzM1urlZB3NNmdOEpio3O4SEAiEA4dQaBMMUD6oZ
      6KK5mwxh4zwn6pE5c+RbW8bjnCcNrFM=
     """},
    {"ICA01_1",
     """
      FTABCDbtEMOVZFl4JAIBNwMnFAEAAADKysrKGCYE7xcbJyYFbrW5TDcGJxMFAAAAysrKyhgkBwEkCAEwCUEE4dU6
      nCV64yurBXeJBgMTkbWK35+Ksmk4revxOWzxLEpBRbrYXpLrfzs31dpp0M9gTEHElk+tLXBFaNa+jK/a7jcKNQEp
      ARgkAmAwBBRQb8P8t5QViOpzbCBlLl8bEXAcajAFFMwTCK+Cz+5QXrI7V7/oajEWZVNfGDALQOk7TUuO4WafSYWX
      BIPkAACe0EazTtwRis207eq2IXG+foDVwphdbGqyVcPErVVMcnAEjCbW5tPpwucfsgry8P4Y
     """,
     """
      MIIBnTCCAUOgAwIBAgIINu0Qw5VkWXgwCgYIKoZIzj0EAwIwIjEgMB4GCisGAQQBgqJ8AQQMEENBQ0FDQUNBMDAw
      MDAwMDEwHhcNMjAxMDE1MTQyMzQzWhcNNDAxMDE1MTQyMzQyWjAiMSAwHgYKKwYBBAGConwBAwwQQ0FDQUNBQ0Ew
      MDAwMDAwNTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABOHVOpwleuMrqwV3iQYDE5G1it+firJpOK3r8Tls8SxK
      QUW62F6S6387N9XaadDPYExBxJZPrS1wRWjWvoyv2u6jYzBhMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQD
      AgEGMB0GA1UdDgQWBBRQb8P8t5QViOpzbCBlLl8bEXAcajAfBgNVHSMEGDAWgBTMEwivgs/uUF6yO1e/6GoxFmVT
      XzAKBggqhkjOPQQDAgNIADBFAiEA6TtNS47hZp9JhZcEg+QAAJ7QRrNO3BGKzbTt6rYhcb4CIH6A1cKYXWxqslXD
      xK1VTHJwBIwm1ubT6cLnH7IK8vD+
     """},
    {"FWSign01",
     """
      FTABCHpgKwkjcsH4JAIBNwMnEwUAAADKysrKGCYE7xcbJyYFbrW5TDcGJxIBAAAA/////ywBD0ZXIFNJR04gQ0VS
      VCAwMRgkBwEkCAEwCUEE/SrkCnR8bVrGyNx5YSuahTw+D7QclP8IW04dAiSFmGXqbH1nu4iENKYNQg/SuZ6UK2r4
      pQ8SdlNcT/AyYXndeDcKNQEoARgkAgE2AwQDGDAEFFIl1YP7cYp8ZFH9r5IqzS02EAXHMAUUUG/D/LeUFYjqc2wg
      ZS5fGxFwHGoYMAtA7T6kFu0ZaQ3lKzhmbVp75uZiCa8pTqRjtJUcrdfEb1qnSk1WD4l9U2Won9448/kRckg5HPW8
      dhb2mQhZM9VjyRg=
     """,
     """
      MIIBzTCCAXKgAwIBAgIIemArCSNywfgwCgYIKoZIzj0EAwIwIjEgMB4GCisGAQQBgqJ8AQMMEENBQ0FDQUNBMDAw
      MDAwMDUwHhcNMjAxMDE1MTQyMzQzWhcNNDAxMDE1MTQyMzQyWjA8MSAwHgYKKwYBBAGConwBAgwQRkZGRkZGRkYw
      MDAwMDAwMTEYMBYGA1UEAwwPRlcgU0lHTiBDRVJUIDAxMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE/SrkCnR8
      bVrGyNx5YSuahTw+D7QclP8IW04dAiSFmGXqbH1nu4iENKYNQg/SuZ6UK2r4pQ8SdlNcT/AyYXndeKN4MHYwDAYD
      VR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCB4AwFgYDVR0lAQH/BAwwCgYIKwYBBQUHAwMwHQYDVR0OBBYEFFIl1YP7
      cYp8ZFH9r5IqzS02EAXHMB8GA1UdIwQYMBaAFFBvw/y3lBWI6nNsIGUuXxsRcBxqMAoGCCqGSM49BAMCA0kAMEYC
      IQDtPqQW7RlpDeUrOGZtWnvm5mIJrylOpGO0lRyt18RvWgIhAKdKTVYPiX1TZaif3jjz+RFySDkc9bx2FvaZCFkz
      1WPJ
     """},
    {"Root02",
     """
      FTABCGANLWVKyKCYJAIBNwMnFAIAAADKysrKJxUdAAAAAACw+hgmBO8XGycmBW61uUw3BicUAgAAAMrKysonFR0A
      AAAAALD6GCQHASQIATAJQQQnUAsgYFLOM3dsYwg/HPEDbqTMf/1hfBdtTK31Ubu0sNmXyuVV2/m8qFbkzHqO3pHg
      pzPhZ8BBZ6bCyfpI8U8LNwo1ASkBJAIBGCQCYDAEFGK+uWcckcNVyG8G+mwIgBRR4aDqMAUUYr65ZxyRw1XIbwb6
      bAiAFFHhoOoYMAtAt+ds05W+0SFRLxD3KnqxWpFgt/A4bOgZNtFazRnIwErRnT61x+rxpcsGQ7tnaFQC4v8eZYC8
      xSwrA6O2pJIAXhg=
     """,
     """
      MIIB5TCCAYqgAwIBAgIIYA0tZUrIoJgwCgYIKoZIzj0EAwIwRDEgMB4GCisGAQQBgqJ8AQQMEENBQ0FDQUNBMDAw
      MDAwMDIxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAwMDAwMDAwMDFEMB4XDTIwMTAxNTE0MjM0M1oXDTQwMTAxNTE0
      MjM0MlowRDEgMB4GCisGAQQBgqJ8AQQMEENBQ0FDQUNBMDAwMDAwMDIxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAw
      MDAwMDAwMDFEMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEJ1ALIGBSzjN3bGMIPxzxA26kzH/9YXwXbUyt9VG7
      tLDZl8rlVdv5vKhW5Mx6jt6R4Kcz4WfAQWemwsn6SPFPC6NmMGQwEgYDVR0TAQH/BAgwBgEB/wIBATAOBgNVHQ8B
      Af8EBAMCAQYwHQYDVR0OBBYEFGK+uWcckcNVyG8G+mwIgBRR4aDqMB8GA1UdIwQYMBaAFGK+uWcckcNVyG8G+mwI
      gBRR4aDqMAoGCCqGSM49BAMCA0kAMEYCIQC352zTlb7RIVEvEPcqerFakWC38Dhs6Bk20VrNGcjASgIhANGdPrXH
      6vGlywZDu2doVALi/x5lgLzFLCsDo7akkgBe
     """},
    {"ICA02",
     """
      FTABCBzFj7/ulkVKJAIBNwMnFAIAAADKysrKJxUdAAAAAACw+hgmBO8XGycmBW61uUw3BicTBAAAAMrKysonFR0A
      AAAAALD6GCQHASQIATAJQQT6n9KMt2p37w45MNWeQSvRjrIO/9UZfvRxOTeTkDeKSAQySBicxKl0F3V+Dnt2cjTZ
      ywPcdSiamXS+Pfdhp1a+Nwo1ASkBJAIAGCQCYDAEFOHnbmd3hR3XdBa93TXsPBN8RyncMAUUYr65ZxyRw1XIbwb6
      bAiAFFHhoOoYMAtAb/pzwEJsnKst5iB26+JLXnniu5jyFKtu6PBDfFV950PHU9rn3fOwJ8LxPiPOOjq51DT8fqFb
      udZ3w2yci1UVQhg=
     """,
     """
      MIIB5DCCAYqgAwIBAgIIHMWPv+6WRUowCgYIKoZIzj0EAwIwRDEgMB4GCisGAQQBgqJ8AQQMEENBQ0FDQUNBMDAw
      MDAwMDIxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAwMDAwMDAwMDFEMB4XDTIwMTAxNTE0MjM0M1oXDTQwMTAxNTE0
      MjM0MlowRDEgMB4GCisGAQQBgqJ8AQMMEENBQ0FDQUNBMDAwMDAwMDQxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAw
      MDAwMDAwMDFEMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE+p/SjLdqd+8OOTDVnkEr0Y6yDv/VGX70cTk3k5A3
      ikgEMkgYnMSpdBd1fg57dnI02csD3HUompl0vj33YadWvqNmMGQwEgYDVR0TAQH/BAgwBgEB/wIBADAOBgNVHQ8B
      Af8EBAMCAQYwHQYDVR0OBBYEFOHnbmd3hR3XdBa93TXsPBN8RyncMB8GA1UdIwQYMBaAFGK+uWcckcNVyG8G+mwI
      gBRR4aDqMAoGCCqGSM49BAMCA0gAMEUCIG/6c8BCbJyrLeYgduviS1554ruY8hSrbujwQ3xVfedDAiEAx1Pa593z
      sCfC8T4jzjo6udQ0/H6hW7nWd8NsnItVFUI=
     """},
    {"Node02_02",
     """
      FTABCA6Z/rTbYgEqJAIBNwMnEwQAAADKysrKJxUdAAAAAACw+hgmBO8XGycmBW61uUw3BicRAgACAN7e3t4nFR0A
      AAAAALD6LAEoVEVTVCBDRVJUIENPTU1PTiBOQU1FIEF0dHIgZm9yIE5vZGUwMl8wMhgkBwEkCAEwCUEE9qCVj7j8
      MlNKek1Eh0tRDzCa3+ZRQis1cGMFiBG31bxWNmbVSNsvNSNN0iIb5AQvzsR0DhBeCLeJaKeUoYQW1zcKNQEoARgk
      AgE2AwQCBAEYMAQUIfQTqijTia9O7iVxHt+hmPdxiIUwBRTh525nd4Ud13QWvd017DwTfEcp3BgwC0AnGw2yEZUU
      1QgCMXY0UiXEqMqewhD2rtwK4QNzd/b4SIa7aiAnQtp1yS1DHfjtusuMMHO4EAqhnUaeyOSSHrgTGA==
     """,
     """
      MIICNTCCAdugAwIBAgIIDpn+tNtiASowCgYIKoZIzj0EAwIwRDEgMB4GCisGAQQBgqJ8AQMMEENBQ0FDQUNBMDAw
      MDAwMDQxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAwMDAwMDAwMDFEMB4XDTIwMTAxNTE0MjM0M1oXDTQwMTAxNTE0
      MjM0MlowdzEgMB4GCisGAQQBgqJ8AQEMEERFREVERURFMDAwMjAwMDIxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAw
      MDAwMDAwMDFEMTEwLwYDVQQDDChURVNUIENFUlQgQ09NTU9OIE5BTUUgQXR0ciBmb3IgTm9kZTAyXzAyMFkwEwYH
      KoZIzj0CAQYIKoZIzj0DAQcDQgAE9qCVj7j8MlNKek1Eh0tRDzCa3+ZRQis1cGMFiBG31bxWNmbVSNsvNSNN0iIb
      5AQvzsR0DhBeCLeJaKeUoYQW16OBgzCBgDAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDAgBgNVHSUBAf8E
      FjAUBggrBgEFBQcDAgYIKwYBBQUHAwEwHQYDVR0OBBYEFCH0E6oo04mvTu4lcR7foZj3cYiFMB8GA1UdIwQYMBaA
      FOHnbmd3hR3XdBa93TXsPBN8RyncMAoGCCqGSM49BAMCA0gAMEUCICcbDbIRlRTVCAIxdjRSJcSoyp7CEPau3Arh
      A3N39vhIAiEAhrtqICdC2nXJLUMd+O26y4wwc7gQCqGdRp7I5JIeuBM=
     """},
    {"Node02_04",
     """
      FTABCHgLmgO9yAJyJAIBNwMnEwQAAADKysrKJxUdAAAAAACw+hgmBO8XGycmBW61uUw3BiYWAhDOqywBDVRlc3RD
      ZXJ0MDJfMDQnFR0AAAAAALD6JhYDAM2rJxEEAAIA3t7e3hgkBwEkCAEwCUEE73AA0A5zLgKe5sEVmrZsoKLmE3TJ
      K29Ft5mJZhVJK33Vqp2H/FbfkPgNiEs/n3k+W6hQDL6Fh6RBwiFbh9ceSjcKNQEoARgkAgE2AwQCBAEYMAQUtEkW
      gBBPw42c+tpp6jCFFEySfSowBRTh525nd4Ud13QWvd017DwTfEcp3BgwC0AtE8KsWAGDd1hLpi0N0c+80aDaIP/n
      YXnl8vaDmlCQcMdbB4l0JnP35QJkzJztwAHJPJ6cBQKQP9c9JeMeQq0kGA==
     """,
     """
      MIICTzCCAfWgAwIBAgIIeAuaA73IAnIwCgYIKoZIzj0EAwIwRDEgMB4GCisGAQQBgqJ8AQMMEENBQ0FDQUNBMDAw
      MDAwMDQxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAwMDAwMDAwMDFEMB4XDTIwMTAxNTE0MjM0M1oXDTQwMTAxNTE0
      MjM0MlowgZAxGDAWBgorBgEEAYKifAEGDAhBQkNFMTAwMjEWMBQGA1UEAwwNVGVzdENlcnQwMl8wNDEgMB4GCisG
      AQQBgqJ8AQUMEEZBQjAwMDAwMDAwMDAwMUQxGDAWBgorBgEEAYKifAEGDAhBQkNEMDAwMzEgMB4GCisGAQQBgqJ8
      AQEMEERFREVERURFMDAwMjAwMDQwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAATvcADQDnMuAp7mwRWatmygouYT
      dMkrb0W3mYlmFUkrfdWqnYf8Vt+Q+A2ISz+feT5bqFAMvoWHpEHCIVuH1x5Ko4GDMIGAMAwGA1UdEwEB/wQCMAAw
      DgYDVR0PAQH/BAQDAgeAMCAGA1UdJQEB/wQWMBQGCCsGAQUFBwMCBggrBgEFBQcDATAdBgNVHQ4EFgQUtEkWgBBP
      w42c+tpp6jCFFEySfSowHwYDVR0jBBgwFoAU4eduZ3eFHdd0Fr3dNew8E3xHKdwwCgYIKoZIzj0EAwIDSAAwRQIg
      LRPCrFgBg3dYS6YtDdHPvNGg2iD/52F55fL2g5pQkHACIQDHWweJdCZz9+UCZMyc7cAByTyenAUCkD/XPSXjHkKt
      JA==
     """},
    {"Node02_06",
     """
      FTABCBAXj20hnkVKJAIBNwMnEwQAAADKysrKJxUdAAAAAACw+hgmBO8XGycmBW61uUw3BicRBgACAN7e3t4nFR0A
      AAAAALD6GCQHASQIATAJQQS7pBVpUmPh2dwXzDItOV4yDabxfVbyAhgWDGhT5iEPQdAQGWP+45FbmoxxdiTfNC0T
      hm3dF1tCi8ONIT1r9cfTNwo1ASgBGCQCATYDBAIEARgwBBRLBBt5frgbMmGarWAPbP14zgR0KDAFFOHnbmd3hR3X
      dBa93TXsPBN8RyncMAYaMBgGA1UdEQQRMA+BDXRlc3RAY2hpcC5vcmcwBiIwIAYIKwYBBQUHAQEEFDASMBAGCCsG
      AQUFBzABhgR0ZXN0GDALQB/gvf0Qi4g9GnASnjGFo3qelgHfYmPyCgqM/uMUBPZ50YWwId3yt6Fs1q9sOO6SBAPs
      tNYWBfPC9/F71hZ4QpMY
     """,
     """
      MIICPjCCAeSgAwIBAgIIEBePbSGeRUowCgYIKoZIzj0EAwIwRDEgMB4GCisGAQQBgqJ8AQMMEENBQ0FDQUNBMDAw
      MDAwMDQxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAwMDAwMDAwMDFEMB4XDTIwMTAxNTE0MjM0M1oXDTQwMTAxNTE0
      MjM0MlowRDEgMB4GCisGAQQBgqJ8AQEMEERFREVERURFMDAwMjAwMDYxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAw
      MDAwMDAwMDFEMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEu6QVaVJj4dncF8wyLTleMg2m8X1W8gIYFgxoU+Yh
      D0HQEBlj/uORW5qMcXYk3zQtE4Zt3RdbQovDjSE9a/XH06OBvzCBvDAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQE
      AwIHgDAgBgNVHSUBAf8EFjAUBggrBgEFBQcDAgYIKwYBBQUHAwEwHQYDVR0OBBYEFEsEG3l+uBsyYZqtYA9s/XjO
      BHQoMB8GA1UdIwQYMBaAFOHnbmd3hR3XdBa93TXsPBN8RyncMBgGA1UdEQQRMA+BDXRlc3RAY2hpcC5vcmcwIAYI
      KwYBBQUHAQEEFDASMBAGCCsGAQUFBzABhgR0ZXN0MAoGCCqGSM49BAMCA0gAMEUCIB/gvf0Qi4g9GnASnjGFo3qe
      lgHfYmPyCgqM/uMUBPZ5AiEA0YWwId3yt6Fs1q9sOO6SBAPstNYWBfPC9/F71hZ4QpM=
     """},
    {"Node02_07",
     """
      FTABCGB4IMAVoNFmJAIBNwMnEwQAAADKysrKJxUdAAAAAACw+hgmBO8XGycmBW61uUw3BicRBwACAN7e3t4nFR0A
      AAAAALD6GCQHASQIATAJQQT3PH/lddi5BtR1//eRLuDhs80jbDJGzy2FPeM5hMH0GBexxbUoAY+Q5iYW6qGHf0cU
      uW/IeG+RswPkRqllCdNhNwo1ASgBGCQCATYDBAIEARgwBBR3fHe2NWXcUfMCBFljxc785wkqHjAFFOHnbmd3hR3X
      dBa93TXsPBN8RyncMAYdMBsGA1UdEQEB/wQRMA+BDXRlc3RAY2hpcC5vcmcwBiIwIAYIKwYBBQUHAQEEFDASMBAG
      CCsGAQUFBzABhgR0ZXN0GDALQKfFk53bGJzYTB6FSLxAwsOvzZgZVIz45cJJ0n2qXtiGGXBGlbcQUP5wGlpnWklV
      mBwofyX2c5OLQ+dxc1T2yC4Y
     """,
     """
      MIICQTCCAeegAwIBAgIIYHggwBWg0WYwCgYIKoZIzj0EAwIwRDEgMB4GCisGAQQBgqJ8AQMMEENBQ0FDQUNBMDAw
      MDAwMDQxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAwMDAwMDAwMDFEMB4XDTIwMTAxNTE0MjM0M1oXDTQwMTAxNTE0
      MjM0MlowRDEgMB4GCisGAQQBgqJ8AQEMEERFREVERURFMDAwMjAwMDcxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAw
      MDAwMDAwMDFEMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE9zx/5XXYuQbUdf/3kS7g4bPNI2wyRs8thT3jOYTB
      9BgXscW1KAGPkOYmFuqhh39HFLlvyHhvkbMD5EapZQnTYaOBwjCBvzAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQE
      AwIHgDAgBgNVHSUBAf8EFjAUBggrBgEFBQcDAgYIKwYBBQUHAwEwHQYDVR0OBBYEFHd8d7Y1ZdxR8wIEWWPFzvzn
      CSoeMB8GA1UdIwQYMBaAFOHnbmd3hR3XdBa93TXsPBN8RyncMBsGA1UdEQEB/wQRMA+BDXRlc3RAY2hpcC5vcmcw
      IAYIKwYBBQUHAQEEFDASMBAGCCsGAQUFBzABhgR0ZXN0MAoGCCqGSM49BAMCA0gAMEUCIQCnxZOd2xic2EwehUi8
      QMLDr82YGVSM+OXCSdJ9ql7YhgIgGXBGlbcQUP5wGlpnWklVmBwofyX2c5OLQ+dxc1T2yC4=
     """},
    {"Node02_08",
     """
      FTABCD5nlHB67LgVJAIBNwMnEwQAAADKysrKJxUdAAAAAACw+hgmBO8XGycmBW61uUw3BiYWoADPqycRCAACAN7e
      3t4mFiAAzasnFR0AAAAAALD6JhYAAc6rGCQHASQIATAJQQSYypc02q/3M5gzbcCk3okt5ioflpAj4DNwhgCF3NwH
      KyNyYHk3ujo0TZRVRrQU8iPScjHJqD1xs5e0MgZiwPXLNwo1ASgBGCQCATYDBAIEARgwBBSpxf1svTi7GDcPjoBk
      Fmr7Hsg5czAFFOHnbmd3hR3XdBa93TXsPBN8RyncGDALQLzoyVBaseS00djyxeUmN6U+9AVKnxjvRZQ9PSNY/X65
      yxIVBKPcHeQtwK7k9RHABWd8ERiLRJh4vX1pPjeCLEcY
     """,
     """
      MIICUjCCAfegAwIBAgIIPmeUcHrsuBUwCgYIKoZIzj0EAwIwRDEgMB4GCisGAQQBgqJ8AQMMEENBQ0FDQUNBMDAw
      MDAwMDQxIDAeBgorBgEEAYKifAEFDBBGQUIwMDAwMDAwMDAwMDFEMB4XDTIwMTAxNTE0MjM0M1oXDTQwMTAxNTE0
      MjM0MlowgZIxGDAWBgorBgEEAYKifAEGDAhBQkNGMDBBMDEgMB4GCisGAQQBgqJ8AQEMEERFREVERURFMDAwMjAw
      MDgxGDAWBgorBgEEAYKifAEGDAhBQkNEMDAyMDEgMB4GCisGAQQBgqJ8AQUMEEZBQjAwMDAwMDAwMDAwMUQxGDAW
      BgorBgEEAYKifAEGDAhBQkNFMDEwMDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABJjKlzTar/czmDNtwKTeiS3m
      Kh+WkCPgM3CGAIXc3AcrI3JgeTe6OjRNlFVGtBTyI9JyMcmoPXGzl7QyBmLA9cujgYMwgYAwDAYDVR0TAQH/BAIw
      ADAOBgNVHQ8BAf8EBAMCB4AwIAYDVR0lAQH/BBYwFAYIKwYBBQUHAwIGCCsGAQUFBwMBMB0GA1UdDgQWBBSpxf1s
      vTi7GDcPjoBkFmr7Hsg5czAfBgNVHSMEGDAWgBTh525nd4Ud13QWvd017DwTfEcp3DAKBggqhkjOPQQDAgNJADBG
      AiEAvOjJUFqx5LTR2PLF5SY3pT70BUqfGO9FlD09I1j9frkCIQDLEhUEo9wd5C3AruT1EcAFZ3wRGItEmHi9fWk+
      N4IsRw==
     """},
    {"PDCID01",
     """
      FTABAQEkAgE3AywBASoYJAQBJAUANwYsAQEqGCQHASQIATAJQQQ5zNSsfllovfGwgBEdklNklPxRYkxwqm1zCNrt
      86FeOGkXexvz0JBH6/Br6N0XviPy+z1jkMbPgoAvYtBTYsAINwo1ASgBGCQCATYDBAIEARgYMAtAOEwb0I/kyqBG
      B5FmDYIUXfv+l9MU0V4ADXXAc69dfH7MGgGFISYYStnr7ICbTHj/84H+MkuviBzIJJ4Wklm9Whg=
     """,
     """
      MIIBSjCB8aADAgECAgEBMAoGCCqGSM49BAMCMAwxCjAIBgNVBAMMASowIBcNMDAwMTAxMDAwMDAxWhgPOTk5OTEy
      MzEyMzU5NTlaMAwxCjAIBgNVBAMMASowWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQ5zNSsfllovfGwgBEdklNk
      lPxRYkxwqm1zCNrt86FeOGkXexvz0JBH6/Br6N0XviPy+z1jkMbPgoAvYtBTYsAIo0IwQDAMBgNVHRMBAf8EAjAA
      MA4GA1UdDwEB/wQEAwIHgDAgBgNVHSUBAf8EFjAUBggrBgEFBQcDAgYIKwYBBQUHAwEwCgYIKoZIzj0EAwIDSAAw
      RQIgOEwb0I/kyqBGB5FmDYIUXfv+l9MU0V4ADXXAc69dfH4CIQDMGgGFISYYStnr7ICbTHj/84H+MkuviBzIJJ4W
      klm9Wg==
     """}
  ]

  # Issuer of each vector that the tests check a signature for.
  @issuers %{
    "Root01" => "Root01",
    "ICA01" => "Root01",
    "Node01_01" => "ICA01",
    "ICA01_1" => "Root01",
    "FWSign01" => "ICA01_1",
    "Root02" => "Root02",
    "ICA02" => "Root02",
    "Node02_02" => "ICA02",
    "Node02_04" => "ICA02",
    "Node02_06" => "ICA02",
    "Node02_07" => "ICA02",
    "Node02_08" => "ICA02"
  }

  defp vector(name) do
    {^name, tlv, der} = List.keyfind!(@vectors, name, 0)
    {Base.decode64!(tlv, ignore: :whitespace), Base.decode64!(der, ignore: :whitespace)}
  end

  defp decoded(name) do
    {tlv, _der} = vector(name)
    {:ok, cert} = OperationalCertificate.decode(tlv)
    cert
  end

  describe "the reference vectors" do
    for {name, _tlv, _der} <- @vectors do
      test "#{name} converts to its DER form and back to the same TLV" do
        {tlv, der} = vector(unquote(name))
        {:ok, cert} = OperationalCertificate.decode(tlv)

        assert OperationalCertificate.to_der(cert) == der
        assert OperationalCertificate.encode(cert) == tlv
      end
    end

    for {name, issuer} <- @issuers do
      test "#{name} is signed by #{issuer}" do
        cert = decoded(unquote(name))
        issuer = decoded(unquote(issuer))

        assert OperationalCertificate.verify(cert, issuer.public_key)
        {other_key, _} = Certificate.generate_keypair()
        refute OperationalCertificate.verify(cert, other_key)
      end
    end

    test "keep repeated attributes in certificate order" do
      assert decoded("Node02_08").subject == [
               case_authenticated_tag: 0xABCF00A0,
               node_id: 0xDEDEDEDE00020008,
               case_authenticated_tag: 0xABCD0020,
               fabric_id: 0xFAB000000000001D,
               case_authenticated_tag: 0xABCE0100
             ]
    end

    test "read the extensions" do
      assert decoded("ICA02").extensions == [
               basic_constraints: %{ca: true, path_len: 0},
               key_usage: [:key_cert_sign, :crl_sign],
               subject_key_id: Base.decode16!("E1E76E6777851DD77416BDDD35EC3C137C4729DC"),
               authority_key_id: Base.decode16!("62BEB9671C91C355C86F06FA6C08801451E1A0EA")
             ]

      assert [_, _, {:ext_key_usage, [:code_signing]} | _] = decoded("FWSign01").extensions
      assert [{:future, _}, {:future, _}] = Enum.take(decoded("Node02_06").extensions, -2)
    end
  end

  describe "sign/2" do
    setup do
      {root_pub, root_priv} = Certificate.generate_keypair()
      {pub, _priv} = Certificate.generate_keypair()

      noc = %OperationalCertificate{
        serial: <<0x12, 0x34>>,
        issuer: [rcac_id: 1, fabric_id: 0x1D],
        subject: [node_id: 0x0102, fabric_id: 0x1D, case_authenticated_tag: 0x00010001],
        not_before: ~U[2026-01-01 00:00:00Z],
        not_after: ~U[2056-01-01 00:00:00Z],
        public_key: pub,
        extensions: [
          basic_constraints: %{ca: false},
          key_usage: [:digital_signature],
          ext_key_usage: [:client_auth, :server_auth],
          subject_key_id: OperationalCertificate.key_id(pub),
          authority_key_id: OperationalCertificate.key_id(root_pub)
        ]
      }

      %{
        noc: OperationalCertificate.sign(noc, root_priv),
        root_pub: root_pub,
        root_priv: root_priv
      }
    end

    test "makes a certificate that survives a TLV round trip", %{noc: noc, root_pub: root_pub} do
      assert {:ok, ^noc} =
               noc |> OperationalCertificate.encode() |> OperationalCertificate.decode()

      assert OperationalCertificate.verify(noc, root_pub)
    end

    test "signs the DER form that X.509 parsers read", %{noc: noc, root_pub: root_pub} do
      der = OperationalCertificate.to_der(noc)

      assert :public_key.pkix_verify(der, {{:ECPoint, root_pub}, {:namedCurve, :secp256r1}})
    end

    test "writes string attributes with their X.509 string type", %{noc: noc} do
      cert = %{
        noc
        | subject: [
            common_name: "Kitchen",
            organization_name: {:printable, "Example"},
            domain_component: "example"
          ]
      }

      assert {:ok, ^cert} =
               cert |> OperationalCertificate.encode() |> OperationalCertificate.decode()

      {:Certificate, tbs, _algorithm, _signature} =
        :public_key.pkix_decode_cert(OperationalCertificate.to_der(cert), :plain)

      {:rdnSequence, rdns} = elem(tbs, 6)
      values = for [{:AttributeTypeAndValue, _oid, value}] <- rdns, do: value

      # OTP decodes each value by its attribute type; a wrong string type fails.
      assert values == [{:utf8String, "Kitchen"}, {:printableString, ~c"Example"}, ~c"example"]
    end

    test "stays valid after a TLV round trip that starts at the Matter epoch", %{
      noc: noc,
      root_pub: root_pub,
      root_priv: root_priv
    } do
      cert = OperationalCertificate.sign(%{noc | not_before: ~U[2000-01-01 00:00:00Z]}, root_priv)
      {:ok, decoded} = cert |> OperationalCertificate.encode() |> OperationalCertificate.decode()

      assert OperationalCertificate.verify(decoded, root_pub)
    end

    test "writes times from 2050 on as GeneralizedTime", %{noc: noc} do
      der = OperationalCertificate.tbs(noc)

      assert der =~ <<0x17, 13, "260101000000Z">>
      assert der =~ <<0x18, 15, "20560101000000Z">>
    end
  end

  describe "decode/1" do
    test "refuses data that is not a Matter certificate" do
      {tlv, der} = vector("Node01_01")

      assert OperationalCertificate.decode(der) == {:error, :invalid_certificate}

      assert OperationalCertificate.decode(binary_part(tlv, 0, 100)) ==
               {:error, :invalid_certificate}

      assert OperationalCertificate.decode(<<>>) == {:error, :invalid_certificate}

      # A peer can send any TLV value where its certificate belongs.
      assert OperationalCertificate.decode(5) == {:error, :invalid_certificate}
    end

    test "refuses another signature algorithm" do
      {tlv, _der} = vector("Node01_01")
      [before, rest] = :binary.split(tlv, <<0x24, 0x02, 0x01>>)

      assert OperationalCertificate.decode(before <> <<0x24, 0x02, 0x02>> <> rest) ==
               {:error, :invalid_certificate}
    end

    test "refuses a distinguished name attribute it does not know" do
      {tlv, _der} = vector("Node01_01")
      # The subject's node id (tag 17) becomes tag 30.
      [before, rest] = :binary.split(tlv, <<0x27, 0x11>>)

      assert OperationalCertificate.decode(before <> <<0x27, 0x1E>> <> rest) ==
               {:error, :invalid_certificate}
    end
  end

  describe "verify_noc/3" do
    setup do
      %{fabric: TestFabric.new(0x1D)}
    end

    test "returns whom a NOC the root signed names", %{fabric: fabric} do
      {noc, _priv} = TestFabric.noc(fabric, 0x0102, cats: [0x0001_0001])

      assert {:ok, %{node_id: 0x0102, fabric_id: 0x1D, case_authenticated_tags: [0x0001_0001]}} =
               OperationalCertificate.verify_noc(noc, nil, fabric.root_public_key)
    end

    test "follows a chain through an ICAC", %{fabric: fabric} do
      icac = TestFabric.icac(fabric)
      {noc, _priv} = TestFabric.noc(fabric, 0x0102, issuer: icac.issuer)

      assert {:ok, %{node_id: 0x0102}} =
               OperationalCertificate.verify_noc(noc, icac.tlv, fabric.root_public_key)

      assert {:error, :invalid_certificate} =
               OperationalCertificate.verify_noc(noc, nil, fabric.root_public_key)
    end

    test "refuses a NOC or ICAC another root signed", %{fabric: fabric} do
      other = TestFabric.new(0x1D)
      {noc, _priv} = TestFabric.noc(other, 0x0102)
      icac = TestFabric.icac(other)
      {icac_noc, _priv} = TestFabric.noc(fabric, 0x0102, issuer: icac.issuer)

      assert {:error, :invalid_certificate} =
               OperationalCertificate.verify_noc(noc, nil, fabric.root_public_key)

      assert {:error, :invalid_certificate} =
               OperationalCertificate.verify_noc(icac_noc, icac.tlv, fabric.root_public_key)
    end

    test "accepts an ICAC that names no fabric", %{fabric: fabric} do
      icac = TestFabric.icac(fabric)
      icac_tlv = reissue(icac.tlv, fabric, &%{&1 | subject: [icac_id: 2]})
      {noc, _priv} = TestFabric.noc(fabric, 0x0102, issuer: icac.issuer)

      assert {:ok, %{fabric_id: 0x1D}} =
               OperationalCertificate.verify_noc(noc, icac_tlv, fabric.root_public_key)
    end

    test "refuses an ICAC that may not sign certificates", %{fabric: fabric} do
      icac = TestFabric.icac(fabric)
      {noc, _priv} = TestFabric.noc(fabric, 0x0102, issuer: icac.issuer)

      for change <- [
            &Keyword.put(&1, :basic_constraints, %{ca: false}),
            &Keyword.put(&1, :key_usage, [:crl_sign])
          ] do
        icac_tlv = reissue(icac.tlv, fabric, &%{&1 | extensions: change.(&1.extensions)})

        assert {:error, :invalid_certificate} =
                 OperationalCertificate.verify_noc(noc, icac_tlv, fabric.root_public_key)
      end
    end

    test "refuses a NOC that is not a node certificate", %{fabric: fabric} do
      {noc, _priv} = TestFabric.noc(fabric, 0x0102)

      for change <- [
            &Keyword.put(&1, :basic_constraints, %{ca: true}),
            &Keyword.put(&1, :key_usage, [:key_cert_sign]),
            &Keyword.put(&1, :ext_key_usage, [:client_auth]),
            &Keyword.delete(&1, :ext_key_usage)
          ] do
        changed = reissue(noc, fabric, &%{&1 | extensions: change.(&1.extensions)})

        assert {:error, :invalid_certificate} =
                 OperationalCertificate.verify_noc(changed, nil, fabric.root_public_key)
      end
    end

    test "refuses a NOC that does not name one operational node and fabric", %{fabric: fabric} do
      {noc, _priv} = TestFabric.noc(fabric, 0x0102)

      for subject <- [
            [node_id: 0, fabric_id: 0x1D],
            [node_id: 0xFFFF_FFFF_0000_0001, fabric_id: 0x1D],
            [node_id: 0x0102, node_id: 0x0103, fabric_id: 0x1D],
            [node_id: 0x0102, fabric_id: 0],
            [node_id: 0x0102]
          ] do
        changed = reissue(noc, fabric, &%{&1 | subject: subject})

        assert {:error, :invalid_certificate} =
                 OperationalCertificate.verify_noc(changed, nil, fabric.root_public_key)
      end
    end

    test "ignores an unknown extension unless it is critical", %{fabric: fabric} do
      icac = TestFabric.icac(fabric)
      {noc, _priv} = TestFabric.noc(fabric, 0x0102)
      {icac_noc, _priv} = TestFabric.noc(fabric, 0x0102, issuer: icac.issuer)

      oid = <<0x06, 3, 0x55, 0x1D, 0x7F>>
      plain = <<0x30, 9, oid::binary, 0x04, 2, 0x05, 0>>
      long = <<0x30, 0x81, 137, oid::binary, 0x04, 0x81, 129, 0::size(129 * 8)>>
      critical = <<0x30, 12, oid::binary, 0x01, 1, 0xFF, 0x04, 2, 0x05, 0>>

      with_extension = fn tlv, extension ->
        reissue(tlv, fabric, &%{&1 | extensions: &1.extensions ++ [future: extension]})
      end

      for extension <- [plain, long] do
        assert {:ok, %{node_id: 0x0102}} =
                 OperationalCertificate.verify_noc(
                   with_extension.(noc, extension),
                   nil,
                   fabric.root_public_key
                 )
      end

      for extension <- [critical, plain <> critical] do
        assert {:error, :invalid_certificate} =
                 OperationalCertificate.verify_noc(
                   with_extension.(noc, extension),
                   nil,
                   fabric.root_public_key
                 )

        assert {:error, :invalid_certificate} =
                 OperationalCertificate.verify_noc(
                   icac_noc,
                   with_extension.(icac.tlv, extension),
                   fabric.root_public_key
                 )
      end
    end

    test "refuses CATs that break the spec's rules", %{fabric: fabric} do
      for cats <- [
            [0x0001_0000],
            [0x0001_0001, 0x0001_0002],
            [0x0001_0001, 0x0002_0001, 0x0003_0001, 0x0004_0001]
          ] do
        {noc, _priv} = TestFabric.noc(fabric, 0x0102, cats: cats)

        assert {:error, :invalid_certificate} =
                 OperationalCertificate.verify_noc(noc, nil, fabric.root_public_key)
      end
    end

    test "refuses an ICAC that names another fabric", %{fabric: fabric} do
      icac = TestFabric.icac(fabric, fabric_id: 0x1E)
      {noc, _priv} = TestFabric.noc(fabric, 0x0102, issuer: icac.issuer)

      assert {:error, :invalid_certificate} =
               OperationalCertificate.verify_noc(noc, icac.tlv, fabric.root_public_key)
    end

    test "refuses everything without a root key or a Matter NOC", %{fabric: fabric} do
      {noc, _priv} = TestFabric.noc(fabric, 0x0102)
      {pub, _priv} = Certificate.generate_keypair()

      assert {:error, :invalid_certificate} = OperationalCertificate.verify_noc(noc, nil, nil)

      assert {:error, :invalid_certificate} =
               OperationalCertificate.verify_noc(
                 MatterEx.CASE.Messages.encode_noc(0x0102, 0x1D, pub),
                 nil,
                 fabric.root_public_key
               )
    end
  end

  # A certificate re-signed by the fabric's root after `change`.
  defp reissue(tlv, fabric, change) do
    {:ok, cert} = OperationalCertificate.decode(tlv)

    cert
    |> change.()
    |> OperationalCertificate.sign(fabric.root_private_key)
    |> OperationalCertificate.encode()
  end
end
