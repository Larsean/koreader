# Dictionary data: sources and licenses

`zhuyin-lite.zyb` (published as a release of this repository, not stored in git) is derived from the
following third-party data. The file carries the license of the data it is derived from, and the notices
below must be kept when it is redistributed.

## License of the file

**GNU Lesser General Public License, version 2.1** (<https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html>),
because the word list and readings come from the libchewing dictionary, which states this license.
The attribution notices for the other sources listed below also apply.

## Sources

| Source | Used for | License | Link |
| --- | --- | --- | --- |
| libchewing-data, v4 dictionary (`dict/chewing_v4`, version 2026.11.16), Chewing project | word list and readings | LGPL-2.1 (the `License` field of the dictionary header) | <https://codeberg.org/chewing/libchewing-data> |
| `yuhuanstudio/PTT-pretrain-zhtw` (Hugging Face dataset) | text from which unigram and bigram counts were taken | Apache-2.0 (dataset card) | <https://huggingface.co/datasets/yuhuanstudio/PTT-pretrain-zhtw> |
| `liswei/news-collection-zhtw` (Hugging Face dataset) | text from which unigram and bigram counts were taken | none stated on the dataset card | <https://huggingface.co/datasets/liswei/news-collection-zhtw> |

## What was changed

The word list was kept; the frequencies were not copied from libchewing but recounted from the two text
corpora above (word segmentation against the word list, then unigram and bigram counts, pruning to the
most useful pairs, quantization). The result was converted to the binary `.zyb` format described in
`zyb.lua`. The file contains words, readings and quantized scores only; no text of the corpora is included.

## Not included

- The language model shipped with libchewing (`static_lm.arpa`, CC BY 4.0) is not part of the file; it was
  replaced by the recounted model described above.
- E-books were used only to measure accuracy and to tune two parameters (interpolation weight and word
  penalty); none of their content is in the file.

## Open point

The `news-collection-zhtw` dataset card does not state a license. Counts derived from it are included in
the file, so if its license turns out to impose conditions, those apply to the file as well.
