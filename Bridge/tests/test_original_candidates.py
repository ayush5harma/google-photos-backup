"""Which addresses of a get_download_urls answer Replicate may try, and in what order."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import gpmc_bridge as bridge  # noqa: E402


def url(name):
    return f"https://lh3.googleusercontent.com/{name}"


def answer(**fields):
    root = {}
    for field, value in fields.items():
        node = root
        *path, last = field.split(".")
        for part in path:
            node = node.setdefault(part, {})
        node[last] = value
    return {"1": {"5": root}}


class CandidateTests(unittest.TestCase):
    def fields(self, decoded):
        return [field for field, _ in bridge._original_candidates(decoded)]

    def test_the_documented_original_comes_first_and_the_edited_photo_last(self):
        decoded = answer(**{"2.5": url("edited"), "2.6": url("original"), "3.6": url("a"), "3.5": url("b")})
        self.assertEqual(self.fields(decoded), ["1.5.2.6", "1.5.3.6", "1.5.3.5", "1.5.2.5"])

    def test_the_cap_is_four_and_the_edited_photo_keeps_its_place(self):
        decoded = answer(**{"2.5": url("edited"), "2.6": url("original"), "3.6": url("a"), "3.5": url("b"), "3.1": url("c")})
        self.assertEqual(self.fields(decoded), ["1.5.2.6", "1.5.3.6", "1.5.3.5", "1.5.2.5"])

    def test_the_cap_is_four_without_an_edited_photo(self):
        decoded = answer(**{f"3.{n}": url(str(n)) for n in range(1, 9)})
        self.assertEqual(self.fields(decoded), ["1.5.3.6", "1.5.3.5", "1.5.3.1", "1.5.3.2"])

    def test_others_under_1_5_come_after_field_3_in_numeric_order(self):
        decoded = answer(**{"3.5": url("a"), "10": url("ten"), "9": url("nine"), "2.7": url("seven")})
        self.assertEqual(self.fields(decoded), ["1.5.3.5", "1.5.2.7", "1.5.9", "1.5.10"])

    def test_the_same_address_twice_is_one_candidate(self):
        decoded = answer(**{"2.6": url("same"), "3.5": url("same"), "2.5": url("edited")})
        self.assertEqual(self.fields(decoded), ["1.5.2.6", "1.5.2.5"])

    def test_only_google_download_hosts_over_https_count(self):
        decoded = answer(**{"2.6": "http://lh3.googleusercontent.com/x", "3.5": "https://evil.test/x", "3.6": "not an address",
                            "9": "https://rr1.googlevideo.com/videoplayback", "8": 5})
        self.assertEqual(self.fields(decoded), ["1.5.9"])

    def test_addresses_inside_lists_are_found(self):
        decoded = {"1": {"5": {"3": [{"5": url("a")}, {"5": url("b")}]}}}
        self.assertEqual(self.fields(decoded), ["1.5.3.[0].5", "1.5.3.[1].5"])

    def test_an_answer_of_the_wrong_shape_has_no_candidates(self):
        for decoded in (None, {}, {"1": None}, {"1": {"5": "x"}}, {"1": {"5": []}}, [], "x"):
            self.assertEqual(bridge._original_candidates(decoded), [], decoded)

    def test_the_host_suffix_is_all_a_log_may_say(self):
        self.assertEqual(bridge._host_suffix("https://rr1---sn-x.googlevideo.com/videoplayback?sig=secret"), "googlevideo.com")
        self.assertEqual(bridge._host_suffix("https://lh3.googleusercontent.com/x?secret=1"), "googleusercontent.com")

    def test_the_answer_shape_holds_keys_and_never_values(self):
        shape = bridge._answer_shape({"1": {"5": {"10": "secret", "2": {"6": "https://lh3.googleusercontent.com/secret", "7": b"https://video.googlevideo.com/secret"},
                                                  "4": [7, b"\x00secret"]}, "3": "secret"}})
        self.assertEqual(shape, ["1.3=text(6)", "1.5.2.6=url(googleusercontent.com)", "1.5.2.7=url(googlevideo.com)",
                                 "1.5.4.[0]=number", "1.5.4.[1]=bytes(7)", "1.5.10=text(6)"])
        self.assertNotIn("secret", " ".join(shape))
        self.assertEqual(bridge._answer_shape(None), ["=NoneType"])
        self.assertEqual(bridge._answer_shape({}), [])
        self.assertEqual(len(bridge._answer_shape({str(n): n for n in range(500)})), 80)

    def test_an_address_outside_1_5_is_a_candidate_after_everything_in_it(self):
        found = bridge._original_candidates({"1": {"5": {"2": {"5": "https://lh3.googleusercontent.com/edited"}, "9": "https://lh3.googleusercontent.com/nine"},
                                                   "8": {"1": b"https://v.googlevideo.com/eight"}}})
        self.assertEqual([path for path, _ in found], ["1.5.9", "1.8.1", "1.5.2.5"])


if __name__ == "__main__":
    unittest.main()
