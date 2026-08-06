$(document).ready(displayIncludesCaseWarning);
$(document).ready(function() {

    // Display warning if user selects no case/artwork on a "New" listing
    $('#condition_combo').change(displayIncludesCaseWarning);
    $('#includes_case_cb').click(displayIncludesCaseWarning);

    // Manage listings "Select All"
    $('#cb_manage_listings_select_all').click(function(event) {  //on click
        if(this.checked) { // check select status
            $('.cb-manage-listings-delete').each(function() { //loop through each checkbox
                this.checked = true;  //select all checkboxes with class "checkbox1"
            });
        }else{
            $('.cb-manage-listings-delete').each(function() { //loop through each checkbox
                this.checked = false; //deselect all checkboxes with class "checkbox1"
            });
        }
    });

});

function displayIncludesCaseWarning() {
  var newSelected = $('#condition_combo').val() === 'New';
  var includesCaseSelected = $('#includes_case_cb').prop('checked');

  if (newSelected && !includesCaseSelected) {
    $('#includes_case_warning').show();
  } else {
    $('#includes_case_warning').hide();
  }
}

<!-- Confirm Dialog show event handler -->
$('#confirmModal').on('show.bs.modal', function (e) {
    $message = $(e.relatedTarget).attr('data-message');
    $(this).find('.modal-body p').text($message);
    $title = $(e.relatedTarget).attr('data-title');
    $(this).find('.modal-title').text($title);

    // Pass form reference to modal for submission on yes/ok
    var form = $(e.relatedTarget)[0].form;
    var $okButton = $(this).find('.modal-footer #confirm');

    $okButton.data('form', form);
    $okButton.data('trigger', $(e.relatedTarget).attr('data-confirm-trigger'));
    $okButton.data('action', $(e.relatedTarget).attr('data-confirm-action'));
});

<!-- Form confirm (yes/ok) handler, submits form -->
$('#confirmModal').find('.modal-footer #confirm').on('click', function() {
    var confirmAction = $(this).data('action');
    if (confirmAction !== undefined) {
        var trigger = $(this).data('trigger') !== undefined ? $(this).data('trigger') : 'action';
        $action = $("input[name='" + trigger + "']");
        if ($action !== undefined) {
            $action.val(confirmAction);
        }
    }
    $(this).data('form').submit();
});

$('[data-toggle="tooltip"]').tooltip();
