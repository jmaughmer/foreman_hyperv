// The scrolling modal body offsets Select2's document-offset math, so
// re-anchor the dropdowns to the body; the partial renders per NIC row, bind once.
if (!window.hypervInterfaceModalSelect2Bound) {
  window.hypervInterfaceModalSelect2Bound = true;
  $(document).on('shown.bs.modal', '#interfaceModal', function () {
    var lang = document.documentElement.getAttribute('lang') || 'en';
    $(this).find('select[name*="[compute_attributes]"]').each(function () {
      var allowClear = $(this).hasClass('include_blank');
      $(this).select2('destroy').select2({
        dropdownParent: $(document.body),
        language: lang,
        width: '100%',
        allowClear: allowClear,
        formatNoMatches: __('No matches found'),
        placeholder: allowClear ? $(this).data('placeholder') || '' : { id: '-1', text: '' }
      });
    });
  });
}
